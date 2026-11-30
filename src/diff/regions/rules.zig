//! Runs the rules over the collected visible edits, in the order `stages` lists them.

const std = @import("std");
const Candidate = @import("candidate.zig").Candidate;
const swaps = @import("rules/swaps.zig");
const corners = @import("rules/corners.zig");
const logical = @import("rules/logical.zig");
const tabs = @import("rules/tabs.zig");
const card_grid = @import("rules/card_grid.zig");
const margin = @import("rules/margin.zig");
const overlay = @import("rules/overlay.zig");

/// The compared pair, the scale and the moves still retained.
pub const Context = @import("rules/context.zig").Context;

/// Assigns the affected side when a translucent backdrop and a new opaque
/// panel explain a full-viewport change. Runs after the regions are final.
pub const classifyOverlay = overlay.classifyOverlay;

/// Each stage declares `apply(context: *Context, storage: []Candidate, count: usize) usize`,
/// which decides itself whether it applies and returns the count of candidates left.
/// A swap must run first: it clears the moves it explains.
const stages = .{ swaps, corners, logical, tabs, card_grid, margin };

/// Applies every stage in order to the first `count` candidates of `storage`
/// and returns the count left; a stage may add a candidate within `storage`.
/// Asserts count is within storage.
pub fn apply(context: *Context, storage: []Candidate, count: usize) usize {
    std.debug.assert(count <= storage.len);
    var len = count;
    inline for (stages) |stage| {
        if (!@hasDecl(stage, "apply")) @compileError(@typeName(stage) ++ " declares no apply");
        len = stage.apply(context, storage, len);
    }
    return len;
}

test {
    std.testing.refAllDecls(@This());
}
