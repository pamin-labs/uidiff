//! The statuses of a comparison and of the process.
const std = @import("std");
const uidiff = @import("uidiff");

/// A comparison's status, each output line's `status` field.
pub const Status = enum(u8) {
    unchanged = 0,
    changed = 1,
    failed = 2,

    /// Whether the comparison found change regions.
    pub fn of(result: uidiff.Comparison) Status {
        return if (result.regions.len == 0) .unchanged else .changed;
    }

    /// The more severe of two statuses; the process exits with the worst.
    pub fn worst(self: Status, other: Status) Status {
        return if (@backingInt(other) > @backingInt(self)) other else self;
    }
};

/// How the process ends: with the worst status of its run, or with a usage
/// error it could not write to stderr, which no output line can carry.
pub const Exit = union(enum) {
    run: Status,
    usage_unwritten,

    /// The process exit status.
    pub fn code(self: Exit) u8 {
        return switch (self) {
            .run => |status| @backingInt(status),
            .usage_unwritten => 3,
        };
    }
};

test "the worst status wins" {
    try std.testing.expectEqual(Status.changed, Status.unchanged.worst(.changed));
    try std.testing.expectEqual(Status.failed, Status.failed.worst(.changed));
}

test "an unwritten usage error exits past every line status" {
    for (std.meta.tags(Status)) |status| {
        try std.testing.expect(Exit.code(.usage_unwritten) > Exit.code(.{ .run = status }));
    }
}

test {
    std.testing.refAllDecls(@This());
}
