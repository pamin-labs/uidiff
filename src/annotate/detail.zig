//! A numbered region's detail: its types, its close-up crops and the focus
//! windows a panoramic sheet shows it on.
const std = @import("std");
const types = @import("detail/types.zig");
const crops = @import("detail/crops.zig");
const focus = @import("detail/focus.zig");

/// The plan for one numbered region: its overview marks, badges and close-up or focus view.
pub const Detail = types.Detail;
/// Close-ups on a side-by-side sheet, marks on a shared focus window on a panoramic one.
pub const View = types.View;
/// A side-by-side detail's crops, one per side, and the sheet rows they take.
pub const CloseUps = types.CloseUps;
/// Where a badge landed: nowhere, alone, or joined to its mark by a leader whose route is clear.
pub const Badge = types.Badge;
/// Widest a close-up may be, in base units; the plan scales it to sheet pixels.
pub const max_crop_width = crops.max_crop_width;
/// Plans both sides' crops at one zoom, the largest that fits each slot, so both show at one scale.
pub const cropPair = crops.cropPair;
/// Sheet rows a close-up takes, counting its border above and below.
pub const framedHeight = crops.framedHeight;
/// Draws one sheet row of a close-up, or of the label saying the region is not on that side.
pub const drawDetail = crops.drawDetail;
/// Draws one sheet row of a crop, sampled straight from the source image without a copy.
pub const drawCrop = crops.drawCrop;
/// One panoramic focus row: the merged source windows of nearby changes and their crops.
pub const Focus = focus.Focus;
/// A region's source window, widened by context in CSS pixels; null without a box or off the image.
pub const focusWindow = focus.focusWindow;
/// Merges focus windows until no two overlap, lays out their rows from start and returns the next free row.
pub const layoutFocus = focus.layoutFocus;

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(types);
    std.testing.refAllDecls(crops);
    std.testing.refAllDecls(focus);
}
