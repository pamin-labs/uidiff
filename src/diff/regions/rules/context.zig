//! What every region rule reads while it runs over the collected edits.

const std = @import("std");
const value = @import("../../../value.zig");

/// The compared pair, the scale and the moves still retained. A rule that
/// explains the retained moves clears `moves`; the other fields stay fixed.
pub const Context = struct {
    pair: value.Pair,
    scale: value.Scale,
    moves: []const value.Move,

    /// Starts a pass over one comparison's collected edits.
    pub fn init(pair: value.Pair, scale: value.Scale, moves: []const value.Move) Context {
        return .{ .pair = pair, .scale = scale, .moves = moves };
    }
};

test {
    std.testing.refAllDecls(@This());
}
