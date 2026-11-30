//! The compared pair, the columns one comparison covers and its device-pixel
//! limits.
const std = @import("std");
const value = @import("../value.zig");
const pixel = @import("pixel.zig");
const ColumnRange = pixel.ColumnRange;

/// The device-pixel limits of one comparison, built once from its scale and
/// merging distance.
pub const Limits = struct {
    /// The largest shift treated as a short scroll.
    scroll_px: usize,
    /// The tallest run of rows a local edit replaces.
    local_px: usize,
};

/// The compared pair and the column span holding every change, in device pixels.
pub const Scope = struct {
    pair: value.Pair,
    span: ColumnRange,
    /// Where to draw a gap with no changed pixels against its background.
    bounds: ColumnRange,
    /// The comparison's limits, the same for every column group.
    limits: Limits,
    /// The independently aligned column lane, if this is a column group.
    frame: ?ColumnRange = null,

    /// The columns a card search may widen into: the column group's lane, or
    /// the whole bounds. Inline because a call made the Linux musl CLIs larger.
    pub inline fn lane(self: Scope) ColumnRange {
        return self.frame orelse self.bounds;
    }
};

test {
    std.testing.refAllDecls(@This());
}
