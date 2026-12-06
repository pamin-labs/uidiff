//! Fails when regenerating the fixtures would change the committed files.
const std = @import("std");
const options = @import("fixture_options");
const cases = @import("cases.zig");
const jpeg = @import("jpeg.zig");

/// A fixture file and the build step that regenerates it.
const Fixture = struct {
    directory: []const u8,
    file: []const u8,
    step: []const u8,
};

const max_fixture_bytes = 4 * 1024 * 1024;

/// Fails, naming the step that regenerates the fixture, when the fresh bytes differ from the stored ones.
fn expectFresh(fixture: Fixture, fresh: []const u8, stored: []const u8) error{StaleFixture}!void {
    if (std.mem.eql(u8, fresh, stored)) return;
    std.debug.print("{s}/{s} is stale; run zig build {s}\n", .{ fixture.directory, fixture.file, fixture.step });
    return error.StaleFixture;
}

test "committed fixtures match a fresh generation byte for byte" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var generated = try std.Io.Dir.cwd().openDir(io, options.generated, .{});
    defer generated.close(io);
    var committed = try std.Io.Dir.cwd().openDir(io, cases.directory, .{});
    defer committed.close(io);
    inline for (cases.files) |file| {
        const fresh = try generated.readFileAlloc(io, file, allocator, .limited(max_fixture_bytes));
        defer allocator.free(fresh);
        const stored = committed.readFileAlloc(io, file, allocator, .limited(max_fixture_bytes)) catch |err| {
            std.debug.print("{s}/{s}: {t}; run zig build {s}\n", .{ cases.directory, file, err, options.fixtures_step });
            return err;
        };
        defer allocator.free(stored);
        try expectFresh(.{ .directory = cases.directory, .file = file, .step = options.fixtures_step }, fresh, stored);
    }
}

test "JPEG profiles match the pinned scalar encoder byte for byte" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var generated = try std.Io.Dir.cwd().openDir(io, options.jpeg_generated, .{});
    defer generated.close(io);
    inline for (jpeg.profiles) |profile| {
        const fresh = try generated.readFileAlloc(io, profile.file, allocator, .limited(max_fixture_bytes));
        defer allocator.free(fresh);
        try expectFresh(.{ .directory = jpeg.directory, .file = profile.file, .step = options.jpeg_fixtures_step }, fresh, profile.encoded());
    }
}

test {
    std.testing.refAllDecls(@This());
}
