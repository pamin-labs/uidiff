//! The statuses of a comparison and of the process.
const std = @import("std");
const uidiff = @import("uidiff");

/// A comparison's status, each output line's `status` field, and the
/// process exit status.
pub const Status = enum(u8) {
    unchanged = 0,
    changed = 1,
    failed = 2,
    /// The process only: a usage error whose message could not be written
    /// to stderr, so the exit status is the one report left.
    usage_unwritten = 3,

    /// Whether the comparison found change regions.
    pub fn of(result: uidiff.Comparison) Status {
        return if (result.regions.len == 0) .unchanged else .changed;
    }

    /// The more severe of two statuses; the process exits with the worst.
    pub fn worst(self: Status, other: Status) Status {
        return if (@backingInt(other) > @backingInt(self)) other else self;
    }
};

test "the worst status wins" {
    try std.testing.expectEqual(Status.changed, Status.unchanged.worst(.changed));
    try std.testing.expectEqual(Status.failed, Status.failed.worst(.changed));
}

test {
    std.testing.refAllDecls(@This());
}
