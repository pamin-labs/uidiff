//! The versioned JSON report of a comparison, shared by the CLI and its consumers.
const std = @import("std");
const value = @import("value.zig");

/// Version-one coordinates in whole device pixels.
pub const Box = struct {
    /// Left edge in source device pixels.
    x: usize,
    /// Top edge in source device pixels.
    y: usize,
    /// Horizontal extent in source device pixels.
    width: usize,
    /// Vertical extent in source device pixels.
    height: usize,

    /// Converts a box that passed Region.check to its wire form.
    fn convert(box: ?value.Box) ?Box {
        return .fromRect((box orelse return null).wholePixels());
    }

    fn fromRect(rect: value.PixelRect) Box {
        return .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height };
    }
};

/// Version-one region. An absent side is serialized as null.
pub const Region = struct {
    /// One-based region number in reading order.
    number: usize,
    /// Classification of the region.
    kind: value.Kind,
    /// Box on the before image, or null when absent on that side.
    before: ?Box,
    /// Box on the after image, or null when absent on that side.
    after: ?Box,

    /// Converts a region that passed Region.check to its wire form.
    fn convert(region: value.Region) Region {
        return .{ .number = region.number, .kind = region.kind(), .before = .convert(region.before), .after = .convert(region.after) };
    }
};

/// Version-one row start and length in source device pixels.
pub const RowRange = struct {
    /// First row of the range in source device pixels.
    y: usize,
    /// Number of rows in the half-open range.
    height: usize,
};

/// Version-one alignment record in source device pixels.
pub const Move = struct {
    /// Aligned rows on the before image.
    before: RowRange,
    /// Aligned rows on the after image.
    after: RowRange,
    /// Left edge of the source columns shared by both sides.
    x: usize,
    /// Number of source columns in the block.
    width: usize,

    /// Converts a comparison's move to its wire form.
    pub fn convert(move: value.Move) Move {
        return .{
            .before = .{ .y = move.before.y, .height = move.before.height },
            .after = .{ .y = move.after.y, .height = move.after.height },
            .x = move.columns.x,
            .width = move.columns.width,
        };
    }
};

/// Version-one content scrolled into view, which is not a region.
pub const Revealed = struct {
    /// Box on the after image.
    after: Box,

    /// Converts revealed content that passed Revealed.check to its wire form.
    pub fn convert(revealed: value.Revealed) Revealed {
        return .{ .after = .fromRect(revealed.after) };
    }
};

/// Versioned response envelope with the combined canvas dimensions.
pub const Report = struct {
    /// Version of the wire schema.
    version: u32,
    /// Numbered regions in reading order.
    regions: []const Region,
    /// Larger source width, in device pixels.
    width: usize,
    /// Larger source height, in device pixels.
    height: usize,
    /// Aligned blocks detected at different vertical positions.
    moves: []const Move = &.{},
    /// Content a scroll brought into view on the after image. Status and
    /// exit codes count regions only.
    revealed: []const Revealed = &.{},
};

/// Output failures, or a region, move or revealed box that fails its check.
pub const WriteError = std.Io.Writer.Error || value.Findings.CheckError;

/// Schema version emitted with each report.
pub const version: u32 = 2;

/// Writes a comparison's whole-pixel boxes without linking float formatting.
/// Checks every region, move and revealed box first, so a failed check
/// writes nothing.
/// The caller owns the writer and its flush.
pub fn write(findings: value.Findings, canvas: value.Size, output: *std.Io.Writer) WriteError!void {
    // Keep invalid geometry from producing a partial report. The report
    // knows only the canvas, so each side is checked against it.
    try findings.check(.initFill(canvas));
    var json: std.json.Stringify = .{ .writer = output };
    try json.beginObject();
    inline for (comptime std.meta.tags(std.meta.FieldEnum(Report))) |field| {
        try json.objectField(@tagName(field));
        switch (field) {
            .version => try json.write(version),
            .width => try json.write(canvas.width),
            .height => try json.write(canvas.height),
            .regions => {
                try json.beginArray();
                for (findings.regions) |region| try json.write(Region.convert(region));
                try json.endArray();
            },
            .moves => {
                try json.beginArray();
                for (findings.moves) |move| try json.write(Move.convert(move));
                try json.endArray();
            },
            .revealed => {
                try json.beginArray();
                for (findings.revealed) |revealed| try json.write(Revealed.convert(revealed));
                try json.endArray();
            },
        }
    }
    try json.endObject();
    try output.writeByte('\n');
}

test "a report writes inserted geometry and a null before box" {
    const allocator = std.testing.allocator;
    const after = value.Box.fromPixels(11, 20, 28, 14);
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    try write(.{ .regions = &.{.{ .number = 1, .after = after }} }, .{ .width = 64, .height = 64 }, &output.writer);
    const parsed = try std.json.parseFromSlice(Report, allocator, output.written(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(version, parsed.value.version);
    try std.testing.expectEqual(@as(usize, 64), parsed.value.width);
    try std.testing.expectEqual(@as(usize, 64), parsed.value.height);
    try std.testing.expectEqualSlices(Region, &.{
        .{ .number = 1, .kind = .inserted, .before = null, .after = .{ .x = 11, .y = 20, .width = 28, .height = 14 } },
    }, parsed.value.regions);
}

test "a report lists revealed content beside the regions and checks it first" {
    const allocator = std.testing.allocator;
    const canvas: value.Size = .{ .width = 64, .height = 64 };
    const shown: value.Revealed = .{ .after = .{ .x = 4, .y = 40, .width = 30, .height = 24 } };
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    try write(.{ .regions = &.{}, .revealed = &.{shown} }, canvas, &output.writer);
    const parsed = try std.json.parseFromSlice(Report, allocator, output.written(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 0), parsed.value.regions.len);
    try std.testing.expectEqualSlices(Revealed, &.{.{ .after = .{ .x = 4, .y = 40, .width = 30, .height = 24 } }}, parsed.value.revealed);
    var outside = shown;
    outside.after.y = 41;
    var refused: std.Io.Writer.Allocating = .init(allocator);
    defer refused.deinit();
    try std.testing.expectError(error.InvalidRevealed, write(.{ .regions = &.{}, .revealed = &.{outside} }, canvas, &refused.writer));
    try std.testing.expectEqual(@as(usize, 0), refused.written().len);
}

test "whole-pixel reports reject fractional geometry before writing" {
    const allocator = std.testing.allocator;
    var rounded: std.Io.Writer.Allocating = .init(allocator);
    defer rounded.deinit();
    var box = value.Box.fromPixels(15, 28, 41, 6);
    box.x += 0.5;
    const edits = [_]value.Region{.{ .number = 1, .after = box }};
    const canvas: value.Size = .{ .width = 90, .height = 60 };
    try std.testing.expectError(error.InvalidRegionBox, write(.{ .regions = &edits }, canvas, &rounded.writer));
    try std.testing.expectEqual(@as(usize, 0), rounded.written().len);
}

test {
    std.testing.refAllDecls(@This());
}
