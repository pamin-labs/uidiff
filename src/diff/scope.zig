//! The compared pair and the columns one comparison covers.
const std = @import("std");
const value = @import("../value.zig");
const pixel = @import("pixel.zig");
const Span = pixel.Span;

/// The compared pair and the column span holding every change, in device pixels.
pub const Scope = struct {
    pair: value.Pair,
    span: Span,
    /// Where to draw a gap with no changed pixels against its background.
    bounds: Span,
    /// The independently aligned column lane, if this is a column group.
    frame: ?Span = null,

    /// The columns a card search may widen into: the column group's lane, or
    /// the whole bounds. Inline because a call made the Linux musl CLIs larger.
    pub inline fn lane(self: Scope) Span {
        return self.frame orelse self.bounds;
    }
};

test {
    std.testing.refAllDecls(@This());
}
