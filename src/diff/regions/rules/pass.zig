//! What every region rule reads while it runs over the collected edits.

const std = @import("std");
const candidate = @import("../candidate.zig");
const text_lines = @import("text_lines.zig");
const value = @import("../../../value.zig");

/// The compared pair, the scale, the moves still retained, the comparison's
/// reporting minimum and the CSS lengths several rules read, in device pixels
/// at that scale. A rule that explains the retained moves clears `moves`; the
/// other fields stay fixed.
pub const Pass = struct {
    /// The images the collected edits were found in.
    pair: value.Pair,
    /// Device pixels per CSS pixel.
    scale: value.Scale,
    /// The moves still retained; empty once a rule explains them.
    moves: []const value.Move,
    /// The fewest changed pixels a region needs: the collector's minimum for
    /// this comparison, for a rule that adds a region without the collector.
    min_pixels: usize,
    /// The space added around each reported box.
    padding_px: f64,
    /// The tallest line of text whose parts the rules join.
    line_height_px: f64,

    /// Starts a pass over one comparison's collected edits, with the
    /// collector's minimum for this comparison. Asserts the scale is valid.
    pub fn init(pair: value.Pair, scale: value.Scale, moves: []const value.Move, min_pixels: usize) Pass {
        std.debug.assert(scale.isValid());
        return .{
            .pair = pair,
            .scale = scale,
            .moves = moves,
            .min_pixels = min_pixels,
            .padding_px = scale.toDevice(candidate.padding),
            .line_height_px = scale.toDevice(text_lines.line_height),
        };
    }
};

test {
    std.testing.refAllDecls(@This());
}
