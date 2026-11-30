//! The compared pair and the columns one comparison covers.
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
};
