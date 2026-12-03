//! Checks answer lines against the failures expected, for the run and answer
//! tests.
const std = @import("std");
const Failed = @import("answers.zig").Failed;

/// A line's `path` key alone; `path` keeps `absent_path` when the line has
/// no such key, and a decoded `null` when it has one holding null. A
/// repeated `path` key is refused (`error.DuplicateField`, std.json's
/// default).
const PathKey = struct {
    path: ?[]const u8 = absent_path,
};

/// Stands for a missing `path` key. It is compared by address, not by
/// text: a decoded path points into the line or the parse arena, never at
/// this constant, so a line whose path reads "(absent)" still has the key.
const absent_path: []const u8 = "(absent)";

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
        try std.testing.expectEqual(want.path != null, try hasPathKey(text));
    }
    try std.testing.expectEqualStrings("", lines.rest());
}

/// Whether a line has a `path` key, even one holding null.
fn hasPathKey(text: []const u8) std.json.ParseError(std.json.Scanner)!bool {
    const key = try std.json.parseFromSlice(PathKey, std.testing.allocator, text, .{ .ignore_unknown_fields = true });
    defer key.deinit();
    const path = key.value.path orelse return true;
    return path.ptr != absent_path.ptr;
}

test "a path key holding null counts as present" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { failed: Failed, options: std.json.Stringify.Options, has_path: bool }{
        .{ .failed = .{ .@"error" = "InvalidInput" }, .options = .{}, .has_path = true },
        .{ .failed = .{ .@"error" = "InvalidInput" }, .options = .{ .emit_null_optional_fields = false }, .has_path = false },
        .{ .failed = .{ .@"error" = "FileNotFound", .path = "a.png" }, .options = .{ .emit_null_optional_fields = false }, .has_path = true },
        .{ .failed = .{ .@"error" = "FileNotFound", .path = absent_path }, .options = .{ .emit_null_optional_fields = false }, .has_path = true },
    };
    for (cases) |case| {
        const text = try std.json.Stringify.valueAlloc(allocator, case.failed, case.options);
        defer allocator.free(text);
        try std.testing.expectEqual(case.has_path, try hasPathKey(text));
    }
}

test {
    std.testing.refAllDecls(@This());
}
