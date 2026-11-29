//! Colors and labels for the sheet.
const std = @import("std");
const value = @import("../../value.zig");
const Pixel = value.Pixel;

/// How the sheet marks a region or revealed content, in legend order. A
/// kind this version does not know is marked as changed.
pub const Mark = enum {
    changed,
    inserted,
    removed,
    /// Content a scroll brought into view: neutral, since it is not a change.
    revealed,

    /// Returns the mark for a region kind.
    pub fn of(kind: value.Kind) Mark {
        return switch (kind) {
            .inserted => .inserted,
            .removed => .removed,
            .changed, _ => .changed,
        };
    }

    /// Returns the mark's sheet label.
    pub fn name(self: Mark) []const u8 {
        return @tagName(self);
    }

    /// Returns the mark's color.
    pub fn tint(self: Mark) Pixel {
        return switch (self) {
            .inserted => .{ 22, 163, 74, 255 },
            .removed => .{ 220, 38, 38, 255 },
            .changed => .{ 234, 148, 0, 255 },
            .revealed => .{ 100, 116, 139, 255 },
        };
    }
};

/// Sheet background color.
pub const page: Pixel = .{ 244, 244, 245, 255 };

/// Primary caption and title color.
pub const ink: Pixel = .{ 24, 24, 27, 255 };

/// Secondary caption and legend color.
pub const secondary: Pixel = .{ 82, 82, 91, 255 };

/// Absent-side label color.
pub const muted: Pixel = .{ 113, 113, 122, 255 };

/// Neutral crop and pane outline color.
pub const outline_gray: Pixel = .{ 212, 212, 216, 255 };

/// Pane shadow tones, outermost first.
pub const pane_shadow = [_]Pixel{ .{ 241, 241, 242, 255 }, .{ 237, 237, 238, 255 }, .{ 232, 232, 234, 255 } };

/// Opaque white for halos and badge glyphs.
pub const white: Pixel = .{ 255, 255, 255, 255 };

/// Gutter color for aligned rows with no displacement.
pub const stationary: Pixel = .{ 228, 228, 231, 255 };

/// Gutter color for the moved row range.
pub const moved_band: Pixel = .{ 196, 215, 245, 255 };

/// Gutter color for inserted or newly visible rows.
pub const insert_band: Pixel = .{ 133, 205, 159, 255 };

/// Gutter color for removed rows.
pub const remove_band: Pixel = .{ 242, 172, 172, 255 };

/// Alignment ribbon caption color.
pub const blue: Pixel = .{ 29, 78, 216, 255 };

test {
    std.testing.refAllDecls(@This());
}
