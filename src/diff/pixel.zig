//! An image's full column range, a pair's common columns and a rectangle's
//! columns, rows that repeat across a column range, bands a pair shows alike
//! and bands of one paint.
const std = @import("std");
const value = @import("../value.zig");
const Image = value.Image;
const Pixel = value.Pixel;
const ColumnRange = value.ColumnRange;

/// Gives every column of the image as one range.
pub fn fullWidth(image: Image) ColumnRange {
    return .{ .x = 0, .width = image.width };
}

/// Gives the columns both images of the pair hold as one range.
pub fn commonColumns(pair: value.Pair) ColumnRange {
    return .{ .x = 0, .width = pair.common().width };
}

/// Gives the columns a whole-pixel rectangle covers as one range.
pub fn columnsOf(rect: value.PixelRect) ColumnRange {
    return .{ .x = rect.x, .width = rect.width };
}

/// Reports whether rows [y, y + height) of a valid image all show `expected`
/// across the columns. Asserts the rows are within the image.
pub fn sameRows(image: Image, y: usize, height: usize, columns: ColumnRange, expected: []const Pixel) bool {
    std.debug.assert(y <= image.height);
    std.debug.assert(height <= image.height - y);
    for (y..y + height) |row| if (!value.sameRun(image.rowRun(row, columns), expected)) return false;
    return true;
}

/// Reports whether `height` rows of the pair's before image from `before_y`
/// across `before_columns` show the same pixels as its after image's rows
/// from `after_y` across `after_columns`. Asserts both bands are within their
/// images and the two column ranges are equally wide.
pub fn sameBand(
    pair: value.Pair,
    before_y: usize,
    after_y: usize,
    height: usize,
    before_columns: ColumnRange,
    after_columns: ColumnRange,
) bool {
    std.debug.assert(before_y <= pair.before.height);
    std.debug.assert(height <= pair.before.height - before_y);
    std.debug.assert(after_y <= pair.after.height);
    std.debug.assert(height <= pair.after.height - after_y);
    std.debug.assert(before_columns.width == after_columns.width);
    for (0..height) |row| {
        const before_run = pair.before.rowRun(before_y + row, before_columns);
        if (!value.sameRun(before_run, pair.after.rowRun(after_y + row, after_columns))) return false;
    }
    return true;
}

/// Reports whether every row of a valid image repeats its first row across
/// the columns. Asserts the image has a row.
pub fn uniformRows(image: Image, columns: ColumnRange) bool {
    std.debug.assert(image.height > 0);
    return sameRows(image, 1, image.height - 1, columns, image.rowRun(0, columns));
}

/// Checks whether an entire band is filled with the same paint across the
/// columns. Asserts the band has a row and the columns are not empty.
pub fn blankBand(image: Image, y: usize, height: usize, columns: ColumnRange) bool {
    std.debug.assert(height > 0);
    std.debug.assert(columns.width > 0);
    const head = image.rowRun(y, columns);
    return value.uniformRun(head) and sameRows(image, y + 1, height - 1, columns, head);
}

test "row views compare only their columns and rows" {
    var pixels: [4 * 3]Pixel = @splat(.{ 1, 2, 3, 255 });
    pixels[2 * 4 + 3] = .{ 9, 9, 9, 255 };
    const image: Image = .{ .width = 4, .height = 3, .pixels = &pixels };
    const left: ColumnRange = .{ .x = 0, .width = 3 };
    const right: ColumnRange = .{ .x = 1, .width = 3 };
    try std.testing.expect(uniformRows(image, left));
    try std.testing.expect(!uniformRows(image, right));
    try std.testing.expect(sameRows(image, 1, 1, right, image.rowRun(0, right)));
    try std.testing.expect(!sameRows(image, 1, 2, right, image.rowRun(0, right)));
}

test {
    std.testing.refAllDecls(@This());
}
