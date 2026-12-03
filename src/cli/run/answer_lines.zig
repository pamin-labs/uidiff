//! Checks answer lines against the failures expected, for the run and answer
//! tests.
const std = @import("std");
const Failed = @import("answers.zig").Failed;

/// Decodes each line of output into a `Failed` and checks it against
/// expected; a failure without a path leaves the key out rather than
/// writing null.
pub fn expectFailures(expected: []const Failed, output: []const u8) (std.json.ParseError(std.json.Scanner) || error{TestExpectedEqual})!void {
    const allocator = std.testing.allocator;
    var lines = std.mem.splitScalar(u8, output, '\n');
    for (expected) |want| {
        const text = lines.next() orelse return error.TestExpectedEqual;
        const line = try std.json.parseFromSlice(Failed, allocator, text, .{});
        defer line.deinit();
        try std.testing.expectEqualDeep(want, line.value);
        const fields = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
        defer fields.deinit();
        try std.testing.expectEqual(want.path != null, fields.value.object.contains("path"));
    }
    try std.testing.expectEqualStrings("", lines.rest());
}

test {
    std.testing.refAllDecls(@This());
}
