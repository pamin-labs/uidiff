//! The files one comparison reads and writes, and the file a failure concerns.
const std = @import("std");

/// The files one comparison reads and writes. Slices borrow the caller's.
pub const Paths = struct {
    /// Path to the before image.
    before: []const u8,
    /// Path to the after image.
    after: []const u8,
    /// Where to write the annotated sheet, if requested. An empty path is
    /// refused as EmptySheetPath before any input is read.
    sheet: ?[]const u8 = null,
};

/// Holds the path of the file a failure concerns, borrowed from Paths.
pub const Diagnostics = struct {
    /// Borrowed input or sheet path associated with a failure, or null.
    path: ?[]const u8 = null,
};

test {
    std.testing.refAllDecls(@This());
}
