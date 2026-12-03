//! A numbered region's detail: its types, its close-up crops and the focus
//! windows a panoramic sheet shows it on.
const std = @import("std");
const types = @import("detail/types.zig");
const crops = @import("detail/crops.zig");
const focus = @import("detail/focus.zig");

/// One numbered region's marks, badges and how its detail is shown.
pub const Detail = types.Detail;
/// A detail's own close-up row or its marks on a shared focus window.
pub const View = types.View;
/// A detail row's paired close-up crops and the sheet rows it covers.
pub const CloseUps = types.CloseUps;
/// A positioned badge, with a leader only when its route is clear.
pub const Badge = types.Badge;
/// Maximum detail column width.
pub const max_crop_width = crops.max_crop_width;
/// Plans both close-up crops at the largest common zoom that fits.
pub const cropPair = crops.cropPair;
/// A close-up crop's sheet height with its border above and below.
pub const framedHeight = crops.framedHeight;
/// Draws one row of a close-up crop, or its absent-side label.
pub const drawDetail = crops.drawDetail;
/// Draws one row of a mapped crop without allocating pixels.
pub const drawCrop = crops.drawCrop;
/// A grouped pair of source windows and their planned sheet crops.
pub const Focus = focus.Focus;
/// The source window with CSS-pixel context around a reported region.
pub const focusWindow = focus.focusWindow;
/// Groups overlapping source windows and lays out the focus rows.
pub const layoutFocus = focus.layoutFocus;

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(types);
    std.testing.refAllDecls(crops);
    std.testing.refAllDecls(focus);
}
