//! A numbered region's detail: its types, its close-up crops and the focus
//! windows a panoramic sheet shows it on.
const std = @import("std");
const types = @import("detail/types.zig");
const crops = @import("detail/crops.zig");
const focus = @import("detail/focus.zig");

pub const Detail = types.Detail;
pub const View = types.View;
pub const CloseUps = types.CloseUps;
pub const Badge = types.Badge;
pub const max_crop_width = crops.max_crop_width;
pub const cropPair = crops.cropPair;
pub const framedHeight = crops.framedHeight;
pub const drawDetail = crops.drawDetail;
pub const paintCrop = crops.paintCrop;
pub const Focus = focus.Focus;
pub const focusWindow = focus.focusWindow;
pub const layoutFocus = focus.layoutFocus;

test {
    std.testing.refAllDecls(types);
    std.testing.refAllDecls(crops);
    std.testing.refAllDecls(focus);
    std.testing.refAllDecls(@This());
}
