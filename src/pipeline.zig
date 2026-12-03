//! Compares two image files: reads and decodes both, compares them, and writes
//! the annotated sheet, replacing its file only once the sheet is complete.
const std = @import("std");
const value = @import("value.zig");
const codec = @import("codec.zig");
const diff = @import("diff.zig");
const annotate = @import("annotate.zig");
const types = @import("pipeline/types.zig");
const inputs = @import("pipeline/inputs.zig");
const destination = @import("pipeline/destination.zig");
const sheet = @import("pipeline/sheet.zig");
const SharedAllocator = @import("pipeline/shared_allocator.zig").SharedAllocator;
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Paths of both inputs and the optional sheet, borrowed from the caller; root exports it.
pub const Paths = types.Paths;
/// Set on failure to the path at fault, borrowed from Paths, so a caller can name it.
pub const Diagnostics = types.Diagnostics;
/// Errors of encodeSheet: rendering the sheet or encoding its PNG.
pub const EncodeSheetError = sheet.EncodeError;
/// Streams the sheet's PNG to a writer, byte for byte what compareFiles writes to a file.
pub const encodeSheet = sheet.encode;

/// Configures the comparison and limits each file decode.
pub const FileCompareOptions = struct {
    /// Settings used by the comparison after decoding the inputs.
    compare: diff.Options = .{},
    /// Per-image decode memory budget in bytes, clamped to uidiff.max_decode_bytes.
    max_decode_bytes: usize = value.max_decode_bytes,
};

/// File, codec, comparison and sheet failures.
pub const FileCompareError = inputs.OpenError || diff.CompareError || sheet.WriteError;

/// One comparison between loading and comparing: its checked options, its
/// paths and its decoded pair. It must not move once loaded, because the
/// decoded images free their blocks through its shared allocator. The
/// library's root shows it only to the uidiff command, which loads one
/// request while it compares the one before.
pub const Loaded = struct {
    checked: diff.Checked,
    paths: Paths,
    shared: SharedAllocator,
    decoded: inputs.DecodedPair,

    /// Releases the decoded pair.
    pub fn deinit(self: *Loaded) void {
        self.decoded.after.deinit();
        self.decoded.before.deinit();
        self.* = undefined;
    }

    /// Checks the options, opens both inputs, preflights the sheet and
    /// decodes both files into self. On failure, diagnostics names the file
    /// concerned, or null when no file is, and self holds nothing to release.
    /// It fills self in place rather than returning a value, since a loaded
    /// pair must not move.
    pub fn load(self: *Loaded, io: Io, allocator: Allocator, paths: Paths, options: FileCompareOptions, diagnostics: *Diagnostics) FileCompareError!void {
        diagnostics.path = null;
        self.checked = try diff.checkOptions(options.compare);
        self.paths = paths;
        self.shared = .{ .io = io, .backing = allocator };
        const opened = try inputs.open(io, allocator, paths, options.max_decode_bytes, diagnostics);
        defer opened.close(io);
        self.decoded = try inputs.decode(io, &self.shared, opened, paths, options.max_decode_bytes, diagnostics);
    }

    /// Compares the loaded pair and writes the sheet when paths.sheet is set.
    /// On failure, diagnostics names the file concerned, or null when no file
    /// is. The caller owns the comparison, allocated from load's allocator.
    pub fn compare(self: *const Loaded, diagnostics: *Diagnostics) FileCompareError!diff.Comparison {
        const io = self.shared.io;
        const allocator = self.shared.backing;
        const pair: value.Pair = .{ .before = self.decoded.before.image, .after = self.decoded.after.image };
        if (self.paths.sheet) |path| {
            // A file may have changed since its header was checked.
            diagnostics.path = path;
            _ = try annotate.minimumSheetSize(pair.before.size(), pair.after.size());
        }
        diagnostics.path = null;
        var result = try diff.compareChecked(allocator, pair, self.checked);
        errdefer result.deinit(allocator);
        if (self.paths.sheet) |path| {
            diagnostics.path = path;
            try sheet.write(io, allocator, path, pair, result);
            diagnostics.path = null;
        }
        return result;
    }
};

/// Checks the options, decodes both files, compares them, and writes the
/// sheet when paths.sheet is set. On failure, diagnostics names the file
/// concerned, or null when no file is. The caller owns the comparison.
pub fn compareFiles(io: Io, allocator: Allocator, paths: Paths, options: FileCompareOptions, diagnostics: *Diagnostics) FileCompareError!diff.Comparison {
    var loaded: Loaded = undefined;
    try loaded.load(io, allocator, paths, options, diagnostics);
    defer loaded.deinit();
    return loaded.compare(diagnostics);
}

/// destination.readsSheetIn against the working directory. The library's
/// root shows it only to the uidiff command.
pub fn readsSheet(io: Io, paths: Paths, sheet_path: []const u8) bool {
    return destination.readsSheetIn(io, .cwd(), paths, sheet_path);
}

test "an empty sheet path is refused before any input is read" {
    var diagnostics: Diagnostics = .{ .path = "stale" };
    try std.testing.expectError(error.EmptySheetPath, compareFiles(std.testing.io, std.testing.allocator, .{ .before = "missing-before", .after = "missing-after", .sheet = "" }, .{}, &diagnostics));
    try std.testing.expectEqual(@as(?[]const u8, null), diagnostics.path);
}

test "a sheet's preflight checks both headers before decoding either" {
    const jpeg = @import("testing/jpeg.zig");
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The header probes, but decoding fails.
    const truncated = jpeg.gray[0 .. jpeg.gray.len - jpeg.eoi.len];
    try tmp.dir.writeFile(io, .{ .sub_path = "before.jpg", .data = truncated });
    const before = try tmp.dir.realPathFileAlloc(io, "before.jpg", allocator);
    defer allocator.free(before);
    const after = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(before).?, "missing.png" });
    defer allocator.free(after);
    const plain: Paths = .{ .before = before, .after = after };
    var diagnostics: Diagnostics = .{};
    try std.testing.expectError(error.InvalidImage, compareFiles(io, allocator, plain, .{}, &diagnostics));
    try std.testing.expectEqualStrings(before, diagnostics.path.?);
    const with_sheet: Paths = .{ .before = before, .after = after, .sheet = "never-written.png" };
    try std.testing.expectError(error.FileNotFound, compareFiles(io, allocator, with_sheet, .{}, &diagnostics));
    try std.testing.expectEqualStrings(after, diagnostics.path.?);
}

test "an invalid scale clears file diagnostics before loading" {
    var diagnostics: Diagnostics = .{ .path = "stale" };
    try std.testing.expectError(error.InvalidScale, compareFiles(std.testing.io, std.testing.allocator, .{ .before = "before", .after = "after" }, .{ .compare = .{ .scale = .{ .factor = 0 } } }, &diagnostics));
    try std.testing.expectEqual(@as(?[]const u8, null), diagnostics.path);
}

test "overlapped decodes preserve PNG and JPEG errors and results" {
    const jpeg = @import("testing/jpeg.zig");
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const before_name = "before.capture";
    const after_name = "after.capture";
    const pixels: [16]value.Pixel = @splat(.{ 100, 120, 80, 160 });
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try codec.encodePng(allocator, .{ .width = 4, .height = 4, .pixels = &pixels }, &output.writer);
    try tmp.dir.writeFile(io, .{ .sub_path = before_name, .data = output.written() });
    try tmp.dir.writeFile(io, .{ .sub_path = after_name, .data = output.written() });
    const before = try tmp.dir.realPathFileAlloc(io, before_name, allocator);
    defer allocator.free(before);
    const after = try tmp.dir.realPathFileAlloc(io, after_name, allocator);
    defer allocator.free(after);
    const paths: Paths = .{ .before = before, .after = after };
    const samples = [_][]const u8{ output.written(), &jpeg.gray };
    for (samples) |before_bytes| {
        for (samples) |after_bytes| {
            var before_image = try codec.decode(allocator, before_bytes, value.max_decode_bytes);
            defer before_image.deinit();
            var after_image = try codec.decode(allocator, after_bytes, value.max_decode_bytes);
            defer after_image.deinit();
            var expected = try diff.compare(allocator, .{ .before = before_image.image, .after = after_image.image }, .{});
            defer expected.deinit(allocator);

            try tmp.dir.writeFile(io, .{ .sub_path = before_name, .data = before_bytes });
            try tmp.dir.writeFile(io, .{ .sub_path = after_name, .data = after_bytes });
            var diagnostics: Diagnostics = .{};
            var actual = try compareFiles(io, allocator, paths, .{}, &diagnostics);
            defer actual.deinit(allocator);
            try std.testing.expectEqualDeep(expected, actual);
            try std.testing.expectEqual(@as(?[]const u8, null), diagnostics.path);
        }
    }

    var diagnostics: Diagnostics = .{};
    const encoded_jpeg = &jpeg.gray;
    const truncated = encoded_jpeg[0 .. encoded_jpeg.len - jpeg.eoi.len];
    try tmp.dir.writeFile(io, .{ .sub_path = before_name, .data = truncated });
    try tmp.dir.writeFile(io, .{ .sub_path = after_name, .data = "unsupported" });
    try std.testing.expectError(error.InvalidImage, compareFiles(io, allocator, paths, .{}, &diagnostics));
    try std.testing.expectEqualStrings(before, diagnostics.path.?);
    try tmp.dir.writeFile(io, .{ .sub_path = before_name, .data = encoded_jpeg });
    try tmp.dir.writeFile(io, .{ .sub_path = after_name, .data = truncated });
    try std.testing.expectError(error.InvalidImage, compareFiles(io, allocator, paths, .{}, &diagnostics));
    try std.testing.expectEqualStrings(after, diagnostics.path.?);
    try tmp.dir.deleteFile(io, after_name);
    try std.testing.expectError(error.FileNotFound, compareFiles(io, allocator, paths, .{}, &diagnostics));
    try std.testing.expectEqualStrings(after, diagnostics.path.?);
    try tmp.dir.writeFile(io, .{ .sub_path = before_name, .data = truncated });
    try std.testing.expectError(error.InvalidImage, compareFiles(io, allocator, paths, .{}, &diagnostics));
    try std.testing.expectEqualStrings(before, diagnostics.path.?);
}

test {
    std.testing.refAllDecls(@This());
}
