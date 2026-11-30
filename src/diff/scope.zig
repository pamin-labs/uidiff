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
    kind: Kind,

    /// Whether the scope is the whole changed span or one independently
    /// aligned column group, with the columns each widens into.
    pub const Kind = union(enum) {
        /// The whole span, and the columns a gap with no changed pixels is
        /// drawn against.
        whole: ColumnRange,
        /// A column group, and its lane. A gap is drawn against the group's
        /// own span.
        group: ColumnRange,
    };

    /// The columns a gap with no changed pixels is drawn against: the whole
    /// scope's bounds, or a column group's span.
    pub fn bounds(self: Scope) ColumnRange {
        return switch (self.kind) {
            .whole => |columns| columns,
            .group => self.span,
        };
    }

    /// The columns a card search may widen into: the column group's lane, or
    /// the whole bounds. Inline because a call made the Linux musl CLIs larger.
    pub inline fn lane(self: Scope) ColumnRange {
        return switch (self.kind) {
            .whole, .group => |columns| columns,
        };
    }
};

test {
    std.testing.refAllDecls(@This());
}
