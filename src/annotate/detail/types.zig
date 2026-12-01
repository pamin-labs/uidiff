//! The types a detail is planned and drawn with: badges, close-ups, focus
//! marks and the detail itself.
const std = @import("std");
const drawing = @import("../drawing.zig");
const value = @import("../../value.zig");
const geometry = @import("../geometry.zig");
const SheetRect = value.SheetRect;
const Crop = geometry.Crop;
const Text = drawing.text.Text;
const Mark = drawing.palette.Mark;
const Region = value.Region;

/// A positioned badge, with a leader only when its route is clear.
pub const Badge = union(enum) {
    none,
    plain: SheetRect,
    linked: SheetRect,

    /// Returns the badge rectangle when placement found room.
    pub fn position(self: Badge) ?SheetRect {
        return switch (self) {
            .none => null,
            .plain, .linked => |rect| rect,
        };
    }
};

/// A detail row's paired close-up crops and the sheet rows it covers.
pub const CloseUps = struct {
    crops: std.EnumArray(value.Side, ?Crop),
    rows: value.SheetRowRange,
};

/// A region's marks and badges on the focus window that shows it.
const FocusMarks = struct {
    /// The region's own index until layoutFocus merges windows, then the
    /// index of the focus that shows it.
    focus: usize,
    marks: std.EnumArray(value.Side, ?SheetRect) = .initFill(null),
    badges: std.EnumArray(value.Side, Badge) = .initFill(.none),
};

/// A detail's own row of close-ups, or its marks on a shared focus window,
/// following the sheet's arrangement.
pub const View = union(geometry.Arrangement) {
    side_by_side: CloseUps,
    panoramic: FocusMarks,
};

/// One numbered region's overview marks and badges, and how its detail is shown.
pub const Detail = struct {
    region: Region,
    marks: std.EnumArray(value.Side, ?SheetRect),
    badges: std.EnumArray(value.Side, Badge) = .initFill(.none),
    number: Text,
    view: View,

    /// Returns how the sheet marks this detail's region.
    pub fn mark(self: *const Detail) Mark {
        return .of(self.region.kind());
    }

    /// Returns the detail's own row of close-ups. Asserts a side-by-side sheet.
    pub fn closeUps(self: *const Detail) *const CloseUps {
        return &self.view.side_by_side;
    }

    /// Returns the detail's marks on its focus window. Asserts a panoramic sheet.
    pub fn focusMarks(self: *const Detail) *const FocusMarks {
        return &self.view.panoramic;
    }

    /// Returns the detail's marks on its focus window for planning to fill
    /// in. Asserts a panoramic sheet.
    pub fn focusMarksPtr(self: *Detail) *FocusMarks {
        return &self.view.panoramic;
    }
};

test {
    std.testing.refAllDecls(@This());
}
