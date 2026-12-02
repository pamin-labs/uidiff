//! Runs the installed CLI against committed images and checks its process contract.
const std = @import("std");
const builtin = @import("builtin");
const uidiff = @import("uidiff");
const canvas = @import("uidiff_testing").canvas;
const png_format = @import("png_format");
const options = @import("e2e_options");
const fixtures = @import("fixtures");
const testing = std.testing;
const allocator = testing.allocator;
const report = uidiff.report;

/// One output line, decoded into the report's own types.
const Line = struct {
    status: u8,
    report: ?report.Report = null,
    @"error": ?[]const u8 = null,
    path: ?[]const u8 = null,
};

const output_limit = std.Io.Limit.limited(4096);
const scale = std.fmt.comptimePrint("{d}", .{fixtures.scale});

/// Pairs the grouped run compares with single runs: a change, a move and no change.
const group_specs = [_]fixtures.Change{ .edit, .insert, .identical };
/// Longer than any request line accepted, and than its input buffer.
const over_long_line_bytes = 1 << 20;

fn run(cwd: std.process.Child.Cwd, comptime argc: usize, args: [argc][]const u8) !std.process.RunResult {
    const exe = try executable();
    defer allocator.free(exe);
    return std.process.run(allocator, testing.io, .{
        .argv = &(.{exe} ++ args),
        .cwd = cwd,
        .stdout_limit = output_limit,
        .stderr_limit = output_limit,
    });
}

fn free(result: std.process.RunResult) void {
    allocator.free(result.stdout);
    allocator.free(result.stderr);
}

fn status(result: std.process.RunResult, expected: u8) !void {
    try testing.expectEqual(std.process.Child.Term{ .exited = expected }, result.term);
}

/// Decodes a run's one output line; the caller deinits it.
fn onlyLine(result: std.process.RunResult) !std.json.Parsed(Line) {
    try testing.expectEqualStrings("", result.stderr);
    const end = std.mem.indexOfScalar(u8, result.stdout, '\n') orelse return error.TestUnexpectedResult;
    try testing.expectEqual(result.stdout.len, end + 1);
    return std.json.parseFromSlice(Line, allocator, result.stdout, .{ .ignore_unknown_fields = true });
}

/// Decodes a successful run's one report and checks its status.
fn onlyReport(result: std.process.RunResult, expected_status: u8) !std.json.Parsed(Line) {
    try status(result, expected_status);
    const line = try onlyLine(result);
    errdefer line.deinit();
    try testing.expectEqual(expected_status, line.value.status);
    try testing.expect(line.value.report != null);
    return line;
}

/// Checks a run that answered its one request with an error line.
fn failure(result: std.process.RunResult, expected_error: []const u8, expected_path: ?[]const u8) !void {
    try status(result, 2);
    const line = try onlyLine(result);
    defer line.deinit();
    try testing.expectEqualDeep(Line{ .status = 2, .@"error" = expected_error, .path = expected_path }, line.value);
}

/// Checks a usage error: the message and usage on stderr, no output line.
fn usageFailure(result: std.process.RunResult, expected: []const u8) !void {
    try status(result, 2);
    try testing.expectEqualStrings("", result.stdout);
    try testing.expectEqualStrings(expected, std.mem.trimEnd(u8, result.stderr, "\r\n"));
}

fn absolute(path: []const u8) ![:0]u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(testing.io, path, allocator);
}

/// Resolves the installed CLI's absolute path. The caller frees it.
fn executable() ![:0]u8 {
    return absolute(options.executable);
}

/// Checks that dir, opened to iterate, holds exactly the entry name.
fn expectOnlyEntry(dir: std.Io.Dir, name: []const u8) !void {
    var entries = dir.iterate();
    const first = (try entries.next(testing.io)) orelse return error.TestExpectedEntry;
    try testing.expectEqualStrings(name, first.name);
    try testing.expectEqual(null, try entries.next(testing.io));
}

/// Runs a comparison with standard output closed and returns its stderr.
fn closedStdoutStderr(environ: *const std.process.Environ.Map) ![]u8 {
    const spec = comptime fixtures.find(.edit);
    const exe = try executable();
    defer allocator.free(exe);
    var child = try std.process.spawn(testing.io, .{
        .argv = &.{ exe, spec.path(.before, .png), spec.path(.after, .png) },
        .environ_map = environ,
        .stdin = .ignore,
        .stdout = .close,
        .stderr = .pipe,
    });
    defer child.kill(testing.io);
    var buffer: [256]u8 = undefined;
    var reader = child.stderr.?.readerStreaming(testing.io, &buffer);
    const stderr = try reader.interface.allocRemaining(allocator, output_limit);
    errdefer allocator.free(stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 2 }, try child.wait(testing.io));
    return stderr;
}

test "generated pairs produce matching versioned reports in every encoding" {
    inline for (fixtures.all) |spec| {
        const bytes = @embedFile(fixtures.embedded_directory ++ "/" ++ comptime spec.expectedFile());
        const expected = try std.json.parseFromSlice(report.Report, allocator, bytes, .{ .ignore_unknown_fields = true });
        defer expected.deinit();
        inline for (comptime std.meta.tags(fixtures.Format)) |format| {
            errdefer std.debug.print("{s}.{s}\n", .{ spec.name, @tagName(format) });
            const result = try run(.inherit, 4, .{ spec.path(.before, format), spec.path(.after, format), "--scale", scale });
            defer free(result);
            const actual = try onlyReport(result, if (expected.value.regions.len == 0) 0 else 1);
            defer actual.deinit();
            try testing.expectEqualDeep(expected.value, actual.value.report.?);
        }
    }
}

test "the CLI prints the package version from build.zig.zon" {
    const result = try run(.inherit, 1, .{"--version"});
    defer free(result);
    try status(result, 0);
    try testing.expectEqualStrings(options.version ++ "\n", result.stdout);
    try testing.expectEqualStrings("", result.stderr);
}

test "an annotated sheet is written atomically beside a normal report" {
    const spec = comptime fixtures.find(.edit);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = try absolute(spec.path(.before, .png));
    defer allocator.free(before);
    const after = try absolute(spec.path(.after, .png));
    defer allocator.free(after);
    {
        const result = try run(.{ .dir = tmp.dir }, 6, .{ before, after, "--scale", scale, "--annotate", "sheet.png" });
        defer free(result);
        const line = try onlyReport(result, 1);
        defer line.deinit();
        try testing.expectEqual(@as(usize, 1), line.value.report.?.regions.len);
    }
    const bytes = try tmp.dir.readFileAlloc(testing.io, "sheet.png", allocator, .limited(uidiff.max_encoded_bytes));
    defer allocator.free(bytes);
    try testing.expect(std.mem.startsWith(u8, bytes, png_format.signature));
    var chunks: png_format.Chunks = .{ .remaining = bytes[png_format.signature.len..] };
    while (chunks.nextChecksums()) |checksums| {
        try testing.expectEqual(checksums.computed, checksums.stored);
    }
    try testing.expectEqual(0, chunks.remaining.len);
    var sheet = try uidiff.decode(allocator, bytes, uidiff.max_decode_bytes);
    defer sheet.deinit();
    var before_decoded = try uidiff.decodeFile(testing.io, allocator, before, uidiff.max_decode_bytes);
    defer before_decoded.deinit();
    var after_decoded = try uidiff.decodeFile(testing.io, allocator, after, uidiff.max_decode_bytes);
    defer after_decoded.deinit();
    var changes = try uidiff.compare(allocator, .{ .before = before_decoded.image, .after = after_decoded.image }, .{ .scale = .{ .factor = fixtures.scale } });
    defer changes.deinit(allocator);
    var expected = try uidiff.renderSheet(allocator, .{ .before = before_decoded.image, .after = after_decoded.image }, changes.findings());
    defer expected.deinit(allocator);
    try testing.expectEqual(expected.width, sheet.image.width);
    try testing.expectEqual(expected.height, sheet.image.height);
    try testing.expectEqualSlices(uidiff.Pixel, expected.pixels, sheet.image.pixels);
    const result = try run(.{ .dir = tmp.dir }, 4, .{ before, after, "--annotate", "missing/sheet.png" });
    defer free(result);
    try failure(result, "FileNotFound", "missing/sheet.png");
    const directory = try run(.{ .dir = tmp.dir }, 4, .{ before, after, "--annotate", "." });
    defer free(directory);
    try failure(directory, "IsDir", ".");
    const empty = try run(.{ .dir = tmp.dir }, 4, .{ before, after, "--annotate", "" });
    defer free(empty);
    try failure(empty, "EmptySheetPath", null);
}

test "a sheet written into a subdirectory leaves no temporary file" {
    const spec = comptime fixtures.find(.edit);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const before = try absolute(spec.path(.before, .png));
    defer allocator.free(before);
    const after = try absolute(spec.path(.after, .png));
    defer allocator.free(after);
    var sub = try tmp.dir.createDirPathOpen(testing.io, "sub", .{ .open_options = .{ .iterate = true } });
    defer sub.close(testing.io);
    const result = try run(.{ .dir = tmp.dir }, 4, .{ before, after, "--annotate", "sub/sheet.png" });
    defer free(result);
    const line = try onlyReport(result, 1);
    defer line.deinit();
    try expectOnlyEntry(sub, "sheet.png");
    try expectOnlyEntry(tmp.dir, "sub");
}

test "annotation refuses input paths and preserves both captures" {
    const spec = comptime fixtures.find(.edit);
    const before = @embedFile(fixtures.embedded_directory ++ "/" ++ comptime spec.file(.before, .png));
    const after = @embedFile(fixtures.embedded_directory ++ "/" ++ comptime spec.file(.after, .png));
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "before.png", .data = before });
    try tmp.dir.writeFile(io, .{ .sub_path = "after.png", .data = after });
    const linked = linked: {
        tmp.dir.symLink(io, "after.png", "alias.png", .{}) catch |err| {
            if (builtin.os.tag == .windows and (err == error.PermissionDenied or err == error.AccessDenied)) break :linked false;
            return err;
        };
        break :linked true;
    };
    inline for (.{ "before.png", "./after.png", "alias.png" }) |sheet| {
        if (!std.mem.eql(u8, sheet, "alias.png") or linked) {
            const result = try run(.{ .dir = tmp.dir }, 4, .{ "before.png", "after.png", "--annotate", sheet });
            defer free(result);
            try failure(result, "SheetIsInput", sheet);
            for ([_][]const u8{ "before.png", "after.png" }, [_][]const u8{ before, after }) |path, expected| {
                const actual = try tmp.dir.readFileAlloc(io, path, allocator, .limited(uidiff.max_encoded_bytes));
                defer allocator.free(actual);
                try testing.expectEqualSlices(u8, expected, actual);
            }
        }
    }
}

test "JSON includes moved device-pixel rows at the current version" {
    const spec = fixtures.all[0];
    const result = try run(.inherit, 4, .{ spec.path(.before, .png), spec.path(.after, .png), "--scale", scale });
    defer free(result);
    const line = try onlyReport(result, 1);
    defer line.deinit();
    const actual = line.value.report.?;
    try testing.expectEqual(report.version, actual.version);
    try testing.expectEqual(@as(usize, 1), actual.regions.len);
    try testing.expectEqual(@as(usize, 1), actual.moves.len);
    const move = actual.moves[0];
    try testing.expectEqualDeep(uidiff.report.Move{
        .before = .{ .y = 320, .height = 848 },
        .after = .{ .y = 416, .height = 848 },
        .x = 128,
        .width = 616,
    }, move);
}

test "sheet encoding keeps nonopaque pixels and their RGB channels" {
    const pixels = [_]uidiff.Pixel{ .{ 60, 15, 230, 0 }, .{ 210, 120, 30, 99 } };
    const image: uidiff.Image = .{ .pixels = &pixels, .width = 2, .height = 1 };
    var encoded: std.Io.Writer.Allocating = .init(allocator);
    defer encoded.deinit();
    try uidiff.encodePng(allocator, image, &encoded.writer);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "input.png", .data = encoded.written() });
    const result = try run(.{ .dir = tmp.dir }, 4, .{ "input.png", "input.png", "--annotate", "sheet.png" });
    defer free(result);
    try status(result, 0);
    const bytes = try tmp.dir.readFileAlloc(testing.io, "sheet.png", allocator, .limited(uidiff.max_encoded_bytes));
    defer allocator.free(bytes);
    var decoded = try uidiff.decode(allocator, bytes, uidiff.max_decode_bytes);
    defer decoded.deinit();
    var expected = try uidiff.renderSheet(allocator, .{ .before = image, .after = image }, .{ .regions = &.{} });
    defer expected.deinit(allocator);
    try testing.expectEqualSlices(uidiff.Pixel, expected.pixels, decoded.image.pixels);
}

test "a wide source uses the preview bounds and rejects a truncated input" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const width = 32_768;
    const pixels = try allocator.alloc(uidiff.Pixel, width);
    defer allocator.free(pixels);
    @memset(pixels, canvas.white);
    var encoded: std.Io.Writer.Allocating = .init(allocator);
    defer encoded.deinit();
    try uidiff.encodePng(allocator, .{ .width = width, .height = 1, .pixels = pixels }, &encoded.writer);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "wide.png", .data = encoded.written() });
    const preview = try run(.{ .dir = tmp.dir }, 4, .{ "wide.png", "wide.png", "--annotate", "sheet.png" });
    defer free(preview);
    try status(preview, 0);
    const sheet = try tmp.dir.readFileAlloc(testing.io, "sheet.png", allocator, .limited(uidiff.max_encoded_bytes));
    defer allocator.free(sheet);
    // Keep the header and the next chunk's length and type, cutting its data.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "wide.png", .data = encoded.written()[0 .. png_format.header_end + png_format.chunk_prefix] });

    const result = try run(.{ .dir = tmp.dir }, 4, .{ "wide.png", "wide.png", "--annotate", "sheet.png" });
    defer free(result);
    try failure(result, "InvalidImage", "wide.png");
    const invalid = try run(.{ .dir = tmp.dir }, 2, .{ "wide.png", "wide.png" });
    defer free(invalid);
    try failure(invalid, "InvalidImage", "wide.png");
    const directory = try run(.{ .dir = tmp.dir }, 4, .{ "wide.png", "wide.png", "--annotate", "." });
    defer free(directory);
    try failure(directory, "IsDir", ".");
    const preserved = try tmp.dir.readFileAlloc(testing.io, "sheet.png", allocator, .limited(uidiff.max_encoded_bytes));
    defer allocator.free(preserved);
    try testing.expectEqualSlices(u8, sheet, preserved);
}

test "a small file claiming a huge 16-bit image is refused within its budget" {
    inline for (fixtures.claims) |claim| {
        const path = comptime claim.path();
        const result = try run(.inherit, 2, .{ path, path });
        defer free(result);
        try failure(result, "ImageTooLarge", path);
    }
}

test "groups and request lines are answered as one run per pair would be" {
    const Request = struct { before: []const u8, after: []const u8, scale: ?[]const u8 = scale, annotate: ?[]const u8 = null };
    const exe = try executable();
    defer allocator.free(exe);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var input: std.Io.Writer.Allocating = .init(allocator);
    defer input.deinit();
    // Each pair's own run's line, as every grouped run must print it byte for byte.
    var expected: std.Io.Writer.Allocating = .init(allocator);
    defer expected.deinit();
    var inputs: [2 * group_specs.len][:0]u8 = undefined;
    var resolved: usize = 0;
    defer for (inputs[0..resolved]) |path| allocator.free(path);
    var worst: u8 = 0;
    inline for (group_specs, 0..) |name, index| {
        const spec = comptime fixtures.find(name);
        inputs[2 * index] = try absolute(spec.path(.before, .png));
        resolved += 1;
        inputs[2 * index + 1] = try absolute(spec.path(.after, .png));
        resolved += 1;
        const before = inputs[2 * index];
        const after = inputs[2 * index + 1];
        const annotated = index == 0;
        // The last group takes no option, so it shows none leaks from the one before.
        const plain = index == group_specs.len - 1;
        const single = if (annotated)
            try run(.{ .dir = tmp.dir }, 6, .{ before, after, "--scale", scale, "--annotate", "single.png" })
        else if (plain)
            try run(.{ .dir = tmp.dir }, 2, .{ before, after })
        else
            try run(.{ .dir = tmp.dir }, 4, .{ before, after, "--scale", scale });
        defer free(single);
        const code: u8 = switch (single.term) {
            .exited => |code| code,
            else => return error.TestUnexpectedResult,
        };
        worst = @max(worst, code);
        try expected.writer.writeAll(single.stdout);
        try std.json.Stringify.value(Request{ .before = before, .after = after, .scale = if (plain) null else scale, .annotate = if (annotated) "stdin.png" else null }, .{ .emit_null_optional_fields = false }, &input.writer);
        try input.writer.writeByte('\n');
    }
    const single_sheet = try tmp.dir.readFileAlloc(testing.io, "single.png", allocator, .limited(uidiff.max_encoded_bytes));
    defer allocator.free(single_sheet);

    {
        const grouped = try run(.{ .dir = tmp.dir }, 12, .{
            inputs[0], inputs[1], "--scale", scale, "--annotate", "grouped.png",
            inputs[2], inputs[3], "--scale", scale, inputs[4],    inputs[5],
        });
        defer free(grouped);
        try status(grouped, worst);
        try testing.expectEqualStrings("", grouped.stderr);
        try testing.expectEqualStrings(expected.written(), grouped.stdout);
        const sheet = try tmp.dir.readFileAlloc(testing.io, "grouped.png", allocator, .limited(uidiff.max_encoded_bytes));
        defer allocator.free(sheet);
        try testing.expectEqualSlices(u8, single_sheet, sheet);
    }

    try std.json.Stringify.value(Request{ .before = "missing.png", .after = inputs[1] }, .{}, &input.writer);
    try input.writer.writeByte('\n');
    try std.json.Stringify.value(Request{ .before = inputs[0], .after = inputs[1], .annotate = "" }, .{ .emit_null_optional_fields = false }, &input.writer);
    try input.writer.writeByte('\n');
    try input.writer.splatByteAll('x', over_long_line_bytes);
    try input.writer.writeByte('\n');
    for ([_]Line{
        .{ .status = 2, .@"error" = "FileNotFound", .path = "missing.png" },
        .{ .status = 2, .@"error" = "EmptySheetPath" },
        .{ .status = 2, .@"error" = "LineTooLong" },
    }) |line| {
        try std.json.Stringify.value(line, .{ .emit_null_optional_fields = false }, &expected.writer);
        try expected.writer.writeByte('\n');
    }

    var child = try std.process.spawn(testing.io, .{ .argv = &.{exe}, .cwd = .{ .dir = tmp.dir }, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore });
    defer child.kill(testing.io);
    try child.stdin.?.writeStreamingAll(testing.io, input.written());
    child.stdin.?.close(testing.io);
    child.stdin = null;
    var buffer: [4096]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(testing.io, &buffer);
    const output = try reader.interface.allocRemaining(allocator, .limited(1 << 20));
    defer allocator.free(output);
    try testing.expectEqual(std.process.Child.Term{ .exited = 2 }, try child.wait(testing.io));
    try testing.expectEqualStrings(expected.written(), output);
    const stdin_sheet = try tmp.dir.readFileAlloc(testing.io, "stdin.png", allocator, .limited(uidiff.max_encoded_bytes));
    defer allocator.free(stdin_sheet);
    try testing.expectEqualSlices(u8, single_sheet, stdin_sheet);
}

test "a closed standard output is named and exits as a failure" {
    const plain = "error(uidiff): stdout: ";
    // The log line's colors follow the environment, as std's default log does
    // on a pipe: CLICOLOR_FORCE adds escape codes and NO_COLOR wins over it.
    const cases = [_]struct { set: []const []const u8, starts: []const u8 }{
        .{ .set = &.{}, .starts = plain },
        .{ .set = &.{"CLICOLOR_FORCE"}, .starts = "\x1b[" },
        .{ .set = &.{ "CLICOLOR_FORCE", "NO_COLOR" }, .starts = plain },
    };
    for (cases) |case| {
        var environ = try testing.environ.createMap(allocator);
        defer environ.deinit();
        _ = environ.swapRemove("CLICOLOR_FORCE");
        _ = environ.swapRemove("NO_COLOR");
        for (case.set) |name| try environ.put(name, "1");
        const stderr = try closedStdoutStderr(&environ);
        defer allocator.free(stderr);
        try testing.expect(std.mem.startsWith(u8, stderr, case.starts));
        try testing.expect(std.mem.indexOf(u8, stderr, "stdout: ") != null);
    }
}

test "a usage error that cannot be written on stderr exits with its own status" {
    const exe = try executable();
    defer allocator.free(exe);
    var child = try std.process.spawn(testing.io, .{
        .argv = &.{ exe, "--unknown" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .close,
    });
    defer child.kill(testing.io);
    try testing.expectEqual(std.process.Child.Term{ .exited = 3 }, try child.wait(testing.io));
}

test "unsupported file identifies just the failing path and error" {
    const path = "tests/fixtures/unsupported.txt";
    const result = try run(.inherit, 2, .{ comptime fixtures.find(.insert).path(.before, .png), path });
    defer free(result);
    try failure(result, "UnsupportedImageFormat", path);
}

test "missing and sparse oversized files fail before decoding" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const result = try run(.{ .dir = tmp.dir }, 2, .{ "missing.png", "after.png" });
        defer free(result);
        try failure(result, "FileNotFound", "missing.png");
    }
    const name = "oversized.png";
    {
        var file = try tmp.dir.createFile(testing.io, name, .{});
        defer file.close(testing.io);
        try file.setLength(testing.io, uidiff.max_encoded_bytes + 1);
    }
    const result = try run(.{ .dir = tmp.dir }, 2, .{ name, "after.png" });
    defer free(result);
    try failure(result, "ImageTooLarge", "oversized.png");
}

test "malformed arguments and invalid scale return usage errors" {
    const usage = comptime std.mem.trimEnd(u8, options.usage, "\r\n");
    const cases = .{
        .{ .{ "before.png", "after.png", "--unknown" }, "unknown option: --unknown" },
        .{ .{ "before.png", "after.png", "--scale", "2", "--scale", "2" }, "option was repeated: --scale" },
        .{ .{ "before.png", "after.png", "--scale" }, "option requires a value: --scale" },
        .{ .{ "before.png", "after.png", "--scale", "nan" }, "scale must be a positive decimal: nan" },
        .{ .{ "before.png", "after.png", "--scale", "0" }, "scale must be a positive decimal: 0" },
        .{ .{ "before.png", "after.png", "--annotate", "--scale" }, "option requires a value: --annotate" },
        .{ .{ "--scale", "2", "before.png", "after.png" }, "options must follow both paths: --scale" },
        .{ .{ "before.png", "--annotate", "sheet.png", "after.png" }, "options must follow both paths: --annotate" },
        .{ .{ "before.png", "after.png", "--json" }, "unknown option: --json" },
        .{ .{"--batch"}, "unknown option: --batch" },
        .{ .{ "--help", "x" }, "option must be used on its own: --help" },
        .{ .{"before.png"}, "expected before and after paths: before.png" },
        .{ .{ "a.png", "b.png", "c.png" }, "expected before and after paths: c.png" },
    };
    inline for (cases) |case| {
        const result = try run(.inherit, case[0].len, case[0]);
        defer free(result);
        try usageFailure(result, "uidiff: " ++ case[1] ++ "\n" ++ usage);
    }
}

test "no arguments with empty piped stdin prints nothing and exits successfully" {
    const exe = try executable();
    defer allocator.free(exe);
    var child = try std.process.spawn(testing.io, .{ .argv = &.{exe}, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
    defer child.kill(testing.io);
    child.stdin.?.close(testing.io);
    child.stdin = null;
    var out_buffer: [256]u8 = undefined;
    var out = child.stdout.?.readerStreaming(testing.io, &out_buffer);
    const output = try out.interface.allocRemaining(allocator, output_limit);
    defer allocator.free(output);
    var err_buffer: [256]u8 = undefined;
    var err = child.stderr.?.readerStreaming(testing.io, &err_buffer);
    const errors = try err.interface.allocRemaining(allocator, output_limit);
    defer allocator.free(errors);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(testing.io));
    try testing.expectEqualStrings("", output);
    try testing.expectEqualStrings("", errors);
}

test "help prints usage on stdout and exits successfully" {
    const result = try run(.inherit, 1, .{"--help"});
    defer free(result);
    try status(result, 0);
    try testing.expectEqualStrings(options.usage, result.stdout);
    try testing.expectEqualStrings("", result.stderr);
}

test "fractional scale rounds the padded box outward in device pixels" {
    const spec = comptime fixtures.find(.edit);
    const result = try run(.inherit, 4, .{ spec.path(.before, .png), spec.path(.after, .png), "--scale", "2.625" });
    defer free(result);
    const line = try onlyReport(result, 1);
    defer line.deinit();
    const box: report.Box = .{ .x = 117, .y = 165, .width = 278, .height = 54 };
    try testing.expectEqualSlices(report.Region, &.{.{ .number = 1, .kind = .changed, .before = box, .after = box }}, line.value.report.?.regions);
}

test "a PNG with a one-pixel diagonal exits with a change report" {
    const width = 200;
    const height = 200;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const pixels = try allocator.alloc(uidiff.Pixel, width * height);
    defer allocator.free(pixels);
    @memset(pixels, canvas.white);
    var encoded: std.Io.Writer.Allocating = .init(allocator);
    defer encoded.deinit();
    const image: uidiff.Image = .{ .width = width, .height = height, .pixels = pixels };
    try uidiff.encodePng(allocator, image, &encoded.writer);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "before.png", .data = encoded.written() });
    for (50..90) |p| pixels[p * width + p] = .{ 0, 0, 0, 255 };
    encoded.clearRetainingCapacity();
    try uidiff.encodePng(allocator, image, &encoded.writer);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "after.png", .data = encoded.written() });

    const result = try run(.{ .dir = tmp.dir }, 2, .{ "before.png", "after.png" });
    defer free(result);
    const line = try onlyReport(result, 1);
    defer line.deinit();
    const expected: report.Box = .{ .x = 46, .y = 46, .width = 48, .height = 48 };
    try testing.expectEqualSlices(report.Region, &.{.{ .number = 1, .kind = .changed, .before = expected, .after = expected }}, line.value.report.?.regions);
}

test {
    std.testing.refAllDecls(@This());
}
