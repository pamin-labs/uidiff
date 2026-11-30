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
    /// The comparison's limits, the same for every column group.
    limits: Limits,
    /// The columns a card search may widen into: the whole scope's bounds, or
    /// a column group's lane.
    lane: ColumnRange,
    /// Whether the scope is the whole changed span or one independently
    /// aligned column group.
    part: enum { whole, group },

    /// The columns a gap with no changed pixels is drawn against: the whole
    /// scope's lane, or a column group's own span. Inline because a call
    /// made the x86_64 Linux musl CLI 112 bytes larger.
    pub inline fn bounds(self: Scope) ColumnRange {
        return switch (self.part) {
            .whole => self.lane,
            .group => self.span,
        };
    }
};

test {
    std.testing.refAllDecls(@This());
}
