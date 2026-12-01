//! Retains visible moves outside reported edits and ends each at its last
//! row of content.

const std = @import("std");
const value = @import("../../value.zig");
const columns = @import("../columns.zig");
const pixel = @import("../pixel.zig");
const Scale = value.Scale;
const Box = value.Box;
const Region = value.Region;

const min_move_height = value.CssPx.init(4);
/// Maximum displacement treated as a short scroll.
const scroll_shift = value.CssPx.init(2);

/// The largest shift, in whole device pixels, treated as a short scroll,
/// clamped to max_px, the canvas's longer side. Shifts are whole rows no
/// longer than the canvas, so clamping and truncating decides each one as
/// the exact device-pixel distance would.
pub fn scrollLimit(scale: Scale, max_px: f64) usize {
    return @intFromFloat(@min(max_px, scale.toDevice(scroll_shift)));
}

/// Compacts moves to visible runs outside the reported edits, each edit
/// widened by padding_px device pixels.
pub fn keepMoves(moves: []value.Move, edits: []const Region, scale: value.Scale, padding_px: f64, scroll_limit_px: usize) usize {
    const minimum = scale.toDevice(min_move_height);
    const slack = padding_px;
    var len: usize = 0;
    for (moves) |move| {
        if (@as(f64, @floatFromInt(move.before.height)) < minimum) continue;
        if (insideEdit(move, edits, slack, move.shift() <= scroll_limit_px)) continue;
        moves[len] = move;
        len += 1;
    }
    return len;
}

/// Ends each move at its last row of content: a run of at least 4 CSS px at
/// its bottom whose rows show, on both sides, the backdrop color the image
/// also shows just left and right of the move's bottom row, where it has
/// columns there. Content cut off at
/// the bottom, such as a bubble under a fixed composer, is not one color
/// across the move's columns, and a thin divider is shorter than the run, so
/// their rows stay. Call it after keepMoves: the minimum height and the edit
/// containment are judged on the untrimmed move. Asserts each move has rows
/// and equal heights on both sides.
pub fn trimBlankTails(moves: []value.Move, pair: value.Pair, scale: Scale) void {
    const shortest = scale.toDevice(min_move_height);
    for (moves) |*move| {
        const tail = blankTail(move.*, pair);
        if (@as(f64, @floatFromInt(tail)) < shortest) continue;
        move.before.height -= tail;
        move.after.height -= tail;
    }
}

fn insideEdit(move: value.Move, edits: []const Region, slack: f64, short_shift: bool) bool {
    for (edits) |edit| {
        const before = edit.before orelse continue;
        const after = edit.after orelse continue;
        if (containsMove(before, move.before, move, slack, short_shift) and
            containsMove(after, move.after, move, slack, short_shift)) return true;
    }
    return false;
}

fn containsMove(box: Box, rows: value.RowRange, move: value.Move, slack: f64, short_shift: bool) bool {
    const top: f64 = @floatFromInt(rows.y);
    const bottom: f64 = @floatFromInt(rows.y + rows.height);
    const left: f64 = @floatFromInt(move.columns.x);
    const right: f64 = @floatFromInt(move.columns.x + move.columns.width);
    if (left >= box.right() or right <= box.x) return false;
    // Sub-scroll offsets at an edited edge can extend into the next
    // alignment band. The edit still explains their overlapping rows.
    if (short_shift) {
        const overlap = @min(bottom, box.bottom() + slack) - @max(top, box.y - slack);
        return 2 * overlap > bottom - top;
    }
    return top >= box.y - slack and bottom <= box.bottom() + slack;
}

fn blankTail(move: value.Move, pair: value.Pair) usize {
    std.debug.assert(move.before.height > 0);
    std.debug.assert(move.before.height == move.after.height);
    const move_columns = move.columns;
    const before_end = move.before.y + move.before.height;
    const after_end = move.after.y + move.after.height;
    if (!columns.blankBand(pair.before, before_end - 1, 1, move_columns)) return 0;
    const backdrop = pair.before.rowRun(before_end - 1, move_columns);
    if (!besideShows(pair.before, before_end - 1, move_columns, backdrop[0]) or
        !besideShows(pair.after, after_end - 1, move_columns, backdrop[0])) return 0;
    // A move keeps at least one row.
    var tail: usize = 0;
    while (tail + 1 < move.before.height and
        pixel.sameRun(pair.before.rowRun(before_end - 1 - tail, move_columns), backdrop) and
        pixel.sameRun(pair.after.rowRun(after_end - 1 - tail, move_columns), backdrop)) tail += 1;
    return tail;
}

// Whether the pixels just left and right of the move columns on row y show color,
// where the image has them: a row of one color that the page around the
// move does not share is content, such as a band drawn across a card.
fn besideShows(image: value.Image, y: usize, move_columns: value.ColumnRange, color: value.Pixel) bool {
    const row = image.row(y);
    const right = move_columns.x + move_columns.width;
    if (move_columns.x > 0 and !value.samePixel(row[move_columns.x - 1], color)) return false;
    return right == image.width or value.samePixel(row[right], color);
}

test {
    const padding = @import("candidate.zig").padding;
    const box = Box.fromPixels(6, 16, 58, 42);
    const edits = [_]Region{.{ .number = 1, .before = box, .after = box }};
    var moves = [_]value.Move{
        .{ .before = .{ .y = 27, .height = 10 }, .after = .{ .y = 34, .height = 10 }, .columns = .{ .x = 10, .width = 50 } },
        .{ .before = .{ .y = 61, .height = 3 }, .after = .{ .y = 70, .height = 3 }, .columns = .{ .x = 10, .width = 50 } },
        .{ .before = .{ .y = 62, .height = 10 }, .after = .{ .y = 73, .height = 10 }, .columns = .{ .x = 10, .width = 50 } },
        .{ .before = .{ .y = 27, .height = 10 }, .after = .{ .y = 34, .height = 10 }, .columns = .{ .x = 80, .width = 40 } },
        .{ .before = .{ .y = 49, .height = 12 }, .after = .{ .y = 50, .height = 12 }, .columns = .{ .x = 10, .width = 50 } },
        .{ .before = .{ .y = 4, .height = 125 }, .after = .{ .y = 6, .height = 125 }, .columns = .{ .x = 10, .width = 50 } },
    };
    try std.testing.expectEqual(@as(usize, 3), keepMoves(&moves, &edits, .one, Scale.one.toDevice(padding), scrollLimit(.one, std.math.inf(f64))));
    try std.testing.expectEqual(@as(usize, 62), moves[0].before.y);
    try std.testing.expectEqual(@as(usize, 80), moves[1].columns.x);
}

test "a move ends at its last content row, not on the backdrop below it" {
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    const shortest: usize = @intFromFloat(Scale.one.toDevice(min_move_height));
    const before = try canvas.Canvas.init(64, 64);
    defer before.deinit();
    const after = try canvas.Canvas.init(64, 80);
    defer after.deinit();
    before.fill(3, 12, 8, 2, canvas.inkShade(70, 4));
    after.fill(3, 28, 8, 2, canvas.inkShade(70, 4));
    const height = 4 + shortest + 1;
    var moves = [_]value.Move{.{ .before = .{ .y = 10, .height = height }, .after = .{ .y = 26, .height = height }, .columns = .{ .x = 0, .width = 64 } }};
    trimBlankTails(&moves, .{ .before = before.view, .after = after.view }, .one);
    try std.testing.expectEqual(value.RowRange{ .y = 10, .height = 4 }, moves[0].before);
    try std.testing.expectEqual(value.RowRange{ .y = 26, .height = 4 }, moves[0].after);
}

test "a move keeps content cut off at its bottom" {
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    const before = try canvas.Canvas.init(64, 64);
    defer before.deinit();
    const after = try canvas.Canvas.init(64, 80);
    defer after.deinit();
    before.fill(3, 34, 40, 6, canvas.inkShade(70, 4));
    after.fill(3, 50, 40, 6, canvas.inkShade(70, 4));
    const cut = value.Move{ .before = .{ .y = 10, .height = 30 }, .after = .{ .y = 26, .height = 30 }, .columns = .{ .x = 0, .width = 64 } };
    var moves = [_]value.Move{cut};
    trimBlankTails(&moves, .{ .before = before.view, .after = after.view }, .one);
    try std.testing.expectEqual(cut, moves[0]);
}

test "a divider thinner than a move at a move's bottom stays in the move" {
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    const shortest: usize = @intFromFloat(Scale.one.toDevice(min_move_height));
    const before = try canvas.Canvas.init(64, 64);
    defer before.deinit();
    const after = try canvas.Canvas.init(64, 80);
    defer after.deinit();
    const height = 4 + shortest + 2 + shortest - 1;
    before.fill(3, 12, 8, 2, canvas.inkShade(70, 4));
    after.fill(3, 28, 8, 2, canvas.inkShade(70, 4));
    before.fill(0, 10 + height - (shortest - 1), 64, shortest - 1, canvas.inkShade(200, 4));
    after.fill(0, 26 + height - (shortest - 1), 64, shortest - 1, canvas.inkShade(200, 4));
    const divided = value.Move{ .before = .{ .y = 10, .height = height }, .after = .{ .y = 26, .height = height }, .columns = .{ .x = 0, .width = 64 } };
    var moves = [_]value.Move{divided};
    trimBlankTails(&moves, .{ .before = before.view, .after = after.view }, .one);
    try std.testing.expectEqual(divided, moves[0]);
}

test "a band of one color the page beside the move does not show stays in the move" {
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    const shortest: usize = @intFromFloat(Scale.one.toDevice(min_move_height));
    const before = try canvas.Canvas.init(64, 64);
    defer before.deinit();
    const after = try canvas.Canvas.init(64, 80);
    defer after.deinit();
    const band = shortest + 1;
    const height = 4 + band;
    before.fill(11, 12, 8, 2, canvas.inkShade(70, 4));
    after.fill(11, 28, 8, 2, canvas.inkShade(70, 4));
    before.fill(8, 10 + 4, 48, band, canvas.inkShade(200, 4));
    after.fill(8, 26 + 4, 48, band, canvas.inkShade(200, 4));
    const card = value.Move{ .before = .{ .y = 10, .height = height }, .after = .{ .y = 26, .height = height }, .columns = .{ .x = 8, .width = 48 } };
    var moves = [_]value.Move{card};
    trimBlankTails(&moves, .{ .before = before.view, .after = after.view }, .one);
    try std.testing.expectEqual(card, moves[0]);
}

test "a blank tail stays when the page beside one side's bottom row differs" {
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    const shortest: usize = @intFromFloat(Scale.one.toDevice(min_move_height));
    const height = 4 + shortest + 1;
    const card = value.Move{ .before = .{ .y = 10, .height = height }, .after = .{ .y = 26, .height = height }, .columns = .{ .x = 8, .width = 48 } };
    // Each case marks one pixel beside one side's bottom row: the before
    // image's left neighbor, then the after image's right neighbor.
    for ([_]struct { side: value.Side, x: usize }{ .{ .side = .before, .x = 7 }, .{ .side = .after, .x = 56 } }) |case| {
        const before = try canvas.Canvas.init(64, 64);
        defer before.deinit();
        const after = try canvas.Canvas.init(64, 80);
        defer after.deinit();
        before.fill(11, 12, 8, 2, canvas.inkShade(70, 4));
        after.fill(11, 28, 8, 2, canvas.inkShade(70, 4));
        switch (case.side) {
            .before => before.fill(case.x, 10 + height - 1, 1, 1, canvas.inkShade(200, 4)),
            .after => after.fill(case.x, 26 + height - 1, 1, 1, canvas.inkShade(200, 4)),
        }
        var moves = [_]value.Move{card};
        trimBlankTails(&moves, .{ .before = before.view, .after = after.view }, .one);
        try std.testing.expectEqual(card, moves[0]);
    }
}

test "a blank tail ends where either side shows content" {
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    const shortest: usize = @intFromFloat(Scale.one.toDevice(min_move_height));
    const before = try canvas.Canvas.init(64, 64);
    defer before.deinit();
    const after = try canvas.Canvas.init(64, 80);
    defer after.deinit();
    const tail = shortest + 1;
    const height = 4 + 3 + 2 + tail;
    before.fill(3, 12, 8, 2, canvas.inkShade(70, 4));
    after.fill(3, 28, 8, 2, canvas.inkShade(70, 4));
    after.fill(3, 26 + height - tail - 2, 8, 2, canvas.inkShade(70, 4));
    var moves = [_]value.Move{.{ .before = .{ .y = 10, .height = height }, .after = .{ .y = 26, .height = height }, .columns = .{ .x = 0, .width = 64 } }};
    trimBlankTails(&moves, .{ .before = before.view, .after = after.view }, .one);
    try std.testing.expectEqual(value.RowRange{ .y = 10, .height = height - tail }, moves[0].before);
    try std.testing.expectEqual(value.RowRange{ .y = 26, .height = height - tail }, moves[0].after);
}

test "a move of backdrop alone keeps one row" {
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    const before = try canvas.Canvas.init(64, 64);
    defer before.deinit();
    const after = try canvas.Canvas.init(64, 80);
    defer after.deinit();
    var moves = [_]value.Move{.{ .before = .{ .y = 10, .height = 30 }, .after = .{ .y = 26, .height = 30 }, .columns = .{ .x = 0, .width = 64 } }};
    trimBlankTails(&moves, .{ .before = before.view, .after = after.view }, .one);
    try std.testing.expectEqual(value.RowRange{ .y = 10, .height = 1 }, moves[0].before);
    try std.testing.expectEqual(value.RowRange{ .y = 26, .height = 1 }, moves[0].after);
}

test {
    std.testing.refAllDecls(@This());
}
