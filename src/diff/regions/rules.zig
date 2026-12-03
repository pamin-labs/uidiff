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

/// One run of the rules: the compared pair, the scale, the moves still
/// retained, the collector's reporting minimum (`min_pixels`), and the region
/// padding (`padding_px`) and text line height (`line_height_px`) in device
/// pixels.
pub const Pass = @import("rules/pass.zig").Pass;

/// Assigns the affected side when a translucent backdrop and a new opaque
/// panel explain a full-viewport change. Runs after the regions are final.
pub const classifyOverlay = overlay.classify;

/// Each stage declares `apply(pass: *Pass, storage: []Candidate, count: usize) usize`,
/// which decides itself whether it applies and returns the count of candidates left.
/// A swap must run first: it clears the moves it explains.
const stages = .{ swaps, corners, logical, tabs, card_grid, margin };

/// Applies every stage in order to the first `count` candidates of `storage`
/// and returns the count left; a stage may add a candidate within `storage`.
/// Asserts count is within storage.
pub fn apply(pass: *Pass, storage: []Candidate, count: usize) usize {
    std.debug.assert(count <= storage.len);
    var kept = count;
    inline for (stages) |stage| {
        if (!@hasDecl(stage, "apply")) @compileError(@typeName(stage) ++ " declares no apply");
        kept = stage.apply(pass, storage, kept);
    }
    return kept;
}

test {
    std.testing.refAllDecls(@This());
}
