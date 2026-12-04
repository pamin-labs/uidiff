//! Compares validated images and emits numbered regions of change.
const std = @import("std");
const value = @import("value.zig");
const columns = @import("diff/columns.zig");
const pixel = @import("diff/pixel.zig");
const rows = @import("diff/rows.zig");
const regions = @import("diff/regions.zig");
const span = @import("diff/span.zig");
const Limits = @import("diff/scope.zig").Limits;
const Scope = @import("diff/scope.zig").Scope;
const Allocator = std.mem.Allocator;
const Box = value.Box;
const Collector = regions.Collector;
const Image = value.Image;
const Scale = value.Scale;
/// Space added around each reported box, in CSS pixels.
pub const padding = regions.padding;
/// Initial distance within which changed groups merge, in CSS pixels.
pub const merge_gap = regions.merge_gap;
/// Fewest changed pixels a merged region needs, unless either image is small.
pub const min_region_pixels = regions.min_region_pixels;

/// The validated scale consumed by compareChecked.
pub const Checked = struct { scale: Scale };

/// Parameters for comparing decoded images.
pub const Options = struct {
    /// Device pixels per CSS pixel.
    scale: Scale = .one,
};

/// Owns the returned regions, moves and revealed content.
pub const Comparison = struct {
    /// Numbered regions in reading order.
    regions: []const value.Region,
    /// Aligned blocks detected at different vertical positions.
    moves: []const value.Move = &.{},
    /// Content scrolled into view on the after image, which is not a region,
    /// in the order its bands were compared.
    revealed: []const value.Revealed = &.{},
    /// The larger width of the two inputs, in device pixels.
    width: usize,
    /// The larger height of the two inputs, in device pixels.
    height: usize,
    /// Device pixels per CSS pixel of the compared images.
    scale: Scale = .one,

    /// Releases the regions, moves and revealed content with the allocator
    /// passed to compare or compareFiles.
    pub fn deinit(self: *Comparison, allocator: Allocator) void {
        allocator.free(self.regions);
        allocator.free(self.moves);
        allocator.free(self.revealed);
        self.* = undefined;
    }

    /// Borrows the regions, moves and revealed content for a report or a sheet.
    pub fn findings(self: Comparison) value.Findings {
        return .{ .regions = self.regions, .moves = self.moves, .revealed = self.revealed, .scale = self.scale };
    }

    /// Returns the combined canvas dimensions.
    pub fn canvas(self: Comparison) value.Size {
        return .{ .width = self.width, .height = self.height };
    }
};

/// Input and scratch-space failures reported by the comparison domain.
pub const CompareError = Allocator.Error || Scale.Invalid || value.Image.Invalid;

/// Rejects a non-positive or non-finite scale before comparison.
pub fn checkOptions(options: Options) Scale.Invalid!Checked {
    if (!options.scale.isValid()) return error.InvalidScale;
    return .{ .scale = options.scale };
}

/// Compares packed RGBA8 images. The caller owns the returned comparison.
pub fn compare(allocator: Allocator, pair: value.Pair, options: Options) CompareError!Comparison {
    return compareChecked(allocator, pair, try checkOptions(options));
}

/// Compares packed RGBA8 images with options already checked. The caller
/// owns the returned comparison.
pub fn compareChecked(allocator: Allocator, pair: value.Pair, options: Checked) CompareError!Comparison {
    const before = pair.before;
    const after = pair.after;
    if (!before.valid() or !after.valid()) return error.InvalidImage;
    const combined = pair.canvas();
    const width = combined.width;
    const height = combined.height;
    const max_gap_px: f64 = @floatFromInt(@max(width, height));
    const gap_px = @min(options.scale.toDevice(merge_gap), max_gap_px);
    const limits: Limits = .{
        .scroll_px = regions.scrollLimit(options.scale, max_gap_px),
        .local_px = regions.localLimit(gap_px, max_gap_px),
    };
    const lane = pixel.commonColumns(pair);
    const changed = columns.span(pair);
    if (changed.width == 0 and before.width == after.width) {
        return .{ .regions = &.{}, .width = width, .height = height, .scale = options.scale };
    }
    // The integer gap and scroll tolerance are clamped to validated image dimensions.
    const capacity = if (changed.width == 0) 1 else Collector.capacity(before.size(), after.size(), @intFromFloat(gap_px));
    var evidence: span.Evidence = try .init(allocator, capacity, before.size(), after.size(), gap_px, max_gap_px);
    defer evidence.deinit(allocator);
    if (changed.width != 0) {
        const scope: Scope = .{ .pair = pair, .span = changed, .limits = limits, .lane = lane, .part = .whole };
        try span.collect(allocator, &evidence, scope);
    }
    if (before.width != after.width) {
        const wider: value.Side = if (before.width > after.width) .before else .after;
        const box = Box.fromPixels(lane.width, 0, width - lane.width, pair.get(wider).height);
        evidence.collector.addSide(wider, box);
    }
    const out = try regions.resolve(allocator, &evidence.collector, &evidence.moves, pair, options.scale, limits.scroll_px);
    errdefer allocator.free(out);
    const moved = try evidence.moves.toOwnedSlice(allocator);
    errdefer allocator.free(moved);
    return .{ .regions = out, .moves = moved, .revealed = try evidence.revealed.toOwnedSlice(allocator), .width = width, .height = height, .scale = options.scale };
}

test "invalid borrowed shapes and non-finite scales fail at the comparison boundary" {
    const one: Image = .{ .width = 1, .height = 1, .pixels = &.{@splat(255)} };
    const wrong: Image = .{ .width = std.math.maxInt(usize), .height = 2, .pixels = one.pixels };
    try std.testing.expectError(error.InvalidImage, compare(std.testing.allocator, .{ .before = wrong, .after = one }, .{}));
    try std.testing.expectError(error.InvalidScale, compare(std.testing.allocator, .{ .before = one, .after = one }, .{ .scale = .{ .factor = std.math.nan(f64) } }));
}

test "a comparison's findings carry its scale to the sheet" {
    const before_pixels = [_]value.Pixel{ .{ 0, 0, 0, 255 }, .{ 10, 0, 0, 255 } };
    const after_pixels = [_]value.Pixel{ .{ 0, 0, 0, 255 }, .{ 64, 0, 0, 255 } };
    const before: Image = .{ .width = 1, .height = before_pixels.len, .pixels = &before_pixels };
    const after: Image = .{ .width = 1, .height = after_pixels.len, .pixels = &after_pixels };
    const scale: Scale = .{ .factor = 2 };
    // Equal images return early; changed ones run the whole comparison.
    for ([_]Image{ before, after }) |target| {
        var result = try compare(std.testing.allocator, .{ .before = before, .after = target }, .{ .scale = scale });
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(scale.factor, result.findings().scale.factor);
    }
}

test "comparison releases each allocation on failure" {
    const fixture = struct {
        fn comparePair(allocator: Allocator, before: Image, after: Image) !void {
            var result = try compare(allocator, .{ .before = before, .after = after }, .{});
            defer result.deinit(allocator);
            try std.testing.expectEqual(@as(usize, 1), result.regions.len);
            try std.testing.expectEqual(value.Kind.inserted, result.regions[0].kind());
        }
    };
    const before_pixels = [_]value.Pixel{ .{ 0, 0, 0, 255 }, .{ 10, 0, 0, 255 }, .{ 20, 0, 0, 255 }, .{ 30, 0, 0, 255 } };
    const after_pixels = before_pixels[0..2].* ++ [_]value.Pixel{.{ 64, 0, 0, 255 }} ++ before_pixels[2..].*;
    const before = Image{ .width = 1, .height = before_pixels.len, .pixels = &before_pixels };
    const after = Image{ .width = 1, .height = after_pixels.len, .pixels = &after_pixels };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, fixture.comparePair, .{ before, after });
}

test {
    const canvas = @import("uidiff_test_canvas");
    std.testing.refAllDecls(canvas.Painters(Image));
}

test {
    std.testing.refAllDecls(@This());
}
