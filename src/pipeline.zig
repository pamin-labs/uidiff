//! Compares two image files: reads and decodes both, compares them, and writes
//! the annotated sheet, replacing its file only once the sheet is complete.
const std = @import("std");
const builtin = @import("builtin");
const value = @import("value.zig");
const codec = @import("codec.zig");
const diff = @import("diff.zig");
const annotate = @import("annotate.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Configures the comparison and limits each file decode.
pub const FileCompareOptions = struct {
    /// Settings used by the comparison after decoding the inputs.
    compare: diff.Options = .{},
    /// Per-image decode memory budget in bytes, clamped to uidiff.max_decode_bytes.
    max_decode_bytes: usize = value.max_decode_bytes,
};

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

/// Failures laying out or encoding a streamed comparison sheet.
pub const EncodeSheetError = annotate.RenderError || codec.EncodeError;

/// Failures rendering, encoding or writing the annotated sheet.
const WriteError = EncodeSheetError || Io.Dir.CreateFileAtomicError ||
    Io.File.Atomic.ReplaceError || Io.File.Writer.Error || Io.Dir.StatFileError || error{ IsDir, SheetIsInput, EmptySheetPath };

/// File, codec, comparison and sheet failures.
pub const FileCompareError = codec.ReadError || codec.DecodeError || diff.CompareError || WriteError;

const DecodedPair = struct { before: codec.Decoded, after: codec.Decoded };

/// The opened inputs of one comparison; the caller of openInputs closes them.
/// after is null when no sheet was requested and after failed to open;
/// decodeInOrder then reports that failure after any failure of before.
const Inputs = struct {
    before: codec.FileInput,
    after: ?codec.FileInput,

    fn close(self: Inputs, io: Io) void {
        self.before.close(io);
        if (self.after) |after| after.close(io);
    }
};

// Decoder blocks retain their allocator until both images are released.
const SharedAllocator = struct {
    io: Io,
    backing: Allocator,
    mutex: Io.Mutex = .init,

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn allocator(self: *SharedAllocator) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn lock(context: *anyopaque) *SharedAllocator {
        // allocator installs self as the vtable context.
        const self: *SharedAllocator = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        return self;
    }

    fn alloc(context: *anyopaque, len: usize, align_: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self = lock(context);
        defer self.mutex.unlock(self.io);
        return self.backing.rawAlloc(len, align_, ra);
    }

    fn resize(context: *anyopaque, block: []u8, align_: std.mem.Alignment, len: usize, ra: usize) bool {
        const self = lock(context);
        defer self.mutex.unlock(self.io);
        return self.backing.rawResize(block, align_, len, ra);
    }

    fn remap(context: *anyopaque, block: []u8, align_: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self = lock(context);
        defer self.mutex.unlock(self.io);
        return self.backing.rawRemap(block, align_, len, ra);
    }

    fn free(context: *anyopaque, block: []u8, align_: std.mem.Alignment, ra: usize) void {
        const self = lock(context);
        defer self.mutex.unlock(self.io);
        self.backing.rawFree(block, align_, ra);
    }
};

/// One comparison between loading and finishing: its checked options, its
/// paths and its decoded pair. It must not move once loaded, because the
/// decoded images free their blocks through its shared allocator. The
/// library's root shows it only to the uidiff command, which loads one
/// request while it finishes the one before.
pub const Loaded = struct {
    checked: diff.Checked,
    paths: Paths,
    shared: SharedAllocator,
    decoded: DecodedPair,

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
        const inputs = try openInputs(io, allocator, paths, options.max_decode_bytes, diagnostics);
        defer inputs.close(io);
        self.decoded = try loadPair(io, &self.shared, inputs, paths, options.max_decode_bytes, diagnostics);
    }

    /// Compares the loaded pair and writes the sheet when paths.sheet is set.
    /// On failure, diagnostics names the file concerned, or null when no file
    /// is. The caller owns the comparison, allocated from load's allocator.
    pub fn finish(self: *const Loaded, diagnostics: *Diagnostics) FileCompareError!diff.Comparison {
        const io = self.shared.io;
        const allocator = self.shared.backing;
        const pair: value.Pair = .{ .before = self.decoded.before.image, .after = self.decoded.after.image };
        if (self.paths.sheet) |path| {
            // A file may have changed since its header was checked.
            diagnostics.path = path;
            _ = try annotate.minimumSheetSize(pair.before.size(), pair.after.size());
        }
        diagnostics.path = null;
        const result = try diff.compareChecked(allocator, pair, self.checked);
        errdefer result.deinit(allocator);
        if (self.paths.sheet) |path| {
            diagnostics.path = path;
            try writeSheet(io, allocator, path, pair, result);
            diagnostics.path = null;
        }
        return result;
    }
};

const write_buffer_bytes = 64 * 1024;

/// Checks the options, decodes both files, compares them, and writes the
/// sheet when paths.sheet is set. On failure, diagnostics names the file
/// concerned, or null when no file is. The caller owns the comparison.
pub fn compareFiles(io: Io, allocator: Allocator, paths: Paths, options: FileCompareOptions, diagnostics: *Diagnostics) FileCompareError!diff.Comparison {
    var loaded: Loaded = undefined;
    try loaded.load(io, allocator, paths, options, diagnostics);
    defer loaded.deinit();
    return loaded.finish(diagnostics);
}

/// Reports whether loading paths may read the file that writing a sheet to
/// sheet replaces or creates: an input is that file under any spelling or
/// link, or the sheet cannot be found and neither can an input, which the
/// sheet may then become. The library's root shows it only to the uidiff
/// command.
pub fn readsSheet(io: Io, paths: Paths, sheet: []const u8) bool {
    return readsSheetIn(io, .cwd(), paths, sheet);
}

/// Streams a comparison sheet as PNG into a caller-supplied writer,
/// compressing a large sheet's strips concurrently through io as
/// compareFiles does, so both give the same bytes.
pub fn encodeSheet(io: Io, allocator: Allocator, pair: value.Pair, regions: []const value.Region, moves: []const value.Move, output: *Io.Writer) EncodeSheetError!void {
    const sheet = try annotate.SheetRows.init(allocator, pair.before, pair.after, regions, moves);
    defer sheet.deinit(allocator);
    try codec.encodePngRowsWithIo(io, allocator, sheet.size(), sheet, output);
}

/// Opens both inputs once, for the sheet's preflight and the decode. With a
/// sheet, checks its destination and both headers before any pixels are read.
fn openInputs(io: Io, allocator: Allocator, paths: Paths, cap: usize, diagnostics: *Diagnostics) FileCompareError!Inputs {
    if (paths.sheet) |path| {
        // An empty path names no file, so diagnostics stays null.
        if (path.len == 0) return error.EmptySheetPath;
        diagnostics.path = path;
        try checkSheetDestination(io, .cwd(), paths, path);
    }
    diagnostics.path = paths.before;
    const before = try codec.FileInput.open(io, paths.before);
    errdefer before.close(io);
    const sheet_path = paths.sheet orelse return .{ .before = before, .after = codec.FileInput.open(io, paths.after) catch null };
    const before_size = try before.probe(io, allocator, cap);
    diagnostics.path = paths.after;
    const after = try codec.FileInput.open(io, paths.after);
    errdefer after.close(io);
    const after_size = try after.probe(io, allocator, cap);
    diagnostics.path = sheet_path;
    _ = try annotate.minimumSheetSize(before_size, after_size);
    return .{ .before = before, .after = after };
}

fn loadPair(io: Io, shared: *SharedAllocator, inputs: Inputs, paths: Paths, cap: usize, diagnostics: *Diagnostics) FileCompareError!DecodedPair {
    const allocator = shared.backing;
    diagnostics.path = paths.before;
    const first = inputs.before;
    const second = inputs.after orelse
        return decodeInOrder(io, allocator, first, null, paths, cap, diagnostics);
    // The caller decodes before while one worker decodes after. Keep the
    // shared allocator and both handles alive until the task has completed.
    const locked = shared.allocator();
    var worker = io.concurrent(codec.FileInput.decode, .{ second, io, locked, cap }) catch
        return decodeInOrder(io, allocator, first, second, paths, cap, diagnostics);
    const first_result = first.decode(io, locked, cap);
    const second_result = worker.await(io);
    var before = first_result catch |err| {
        if (second_result) |image| {
            var unused = image;
            unused.deinit();
        } else |_| {}
        return err;
    };
    errdefer before.deinit();
    diagnostics.path = paths.after;
    return .{ .before = before, .after = try second_result };
}

fn decodeInOrder(io: Io, allocator: Allocator, first: codec.FileInput, second: ?codec.FileInput, paths: Paths, cap: usize, diagnostics: *Diagnostics) FileCompareError!DecodedPair {
    diagnostics.path = paths.before;
    var before = try first.decode(io, allocator, cap);
    errdefer before.deinit();
    diagnostics.path = paths.after;
    const after = if (second) |input| try input.decode(io, allocator, cap) else try codec.decodeFile(io, allocator, paths.after, cap);
    return .{ .before = before, .after = after };
}

fn writeSheet(io: Io, allocator: Allocator, path: []const u8, pair: value.Pair, result: diff.Comparison) WriteError!void {
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer file.deinit(io);
    // The file writer reads only bytes it has buffered.
    const buffer = try value.allocUnfilled(u8, allocator, write_buffer_bytes);
    defer value.freeUnfilled(u8, allocator, buffer);
    var writer = file.file.writer(io, buffer);
    encodeSheet(io, allocator, pair, result.regions, result.moves, &writer.interface) catch |err| switch (err) {
        error.WriteFailed => return writer.err orelse err,
        else => |other| return other,
    };
    writer.interface.flush() catch return writer.err orelse error.WriteFailed;
    try file.replace(io);
}

/// A directory cannot be replaced by the sheet (the atomic replace reports it
/// only as Unexpected), and a sheet path naming an input would replace that
/// capture, so both are refused before anything is read or written. A link to
/// an input is refused too: the user named an input, almost surely by mistake.
fn checkSheetDestination(io: Io, dir: Io.Dir, paths: Paths, path: []const u8) WriteError!void {
    const sheet = dir.statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |other| return other,
    };
    if (sheet.kind == .directory) return error.IsDir;
    if (sheet.kind != .file) return;
    // Loading reports an input it cannot find under the input's own path.
    if (isInput(io, dir, paths, sheet)) return error.SheetIsInput;
}

fn readsSheetIn(io: Io, dir: Io.Dir, paths: Paths, sheet: []const u8) bool {
    const file = dir.statFile(io, sheet, .{}) catch |err| {
        // A missing sheet is created; an input not found may name it.
        if (err != error.FileNotFound) return true;
        for ([_][]const u8{ paths.before, paths.after }) |input_path| {
            _ = dir.statFile(io, input_path, .{}) catch return true;
        }
        return false;
    };
    return isInput(io, dir, paths, file);
}

/// Whether either input, as found now, is file; an input not found is not.
fn isInput(io: Io, dir: Io.Dir, paths: Paths, file: Io.File.Stat) bool {
    for ([_][]const u8{ paths.before, paths.after }) |input_path| {
        const input = dir.statFile(io, input_path, .{}) catch continue;
        if (sameFile(input, file)) return true;
    }
    return false;
}

// Every spelling, symlink or hard link of one file shares all four fields.
// std.Io.File.Stat has no volume id; two files on different volumes matching
// on all four, to the nanosecond, only refuse the write, never lose data.
fn sameFile(a: Io.File.Stat, b: Io.File.Stat) bool {
    return a.inode == b.inode and a.size == b.size and
        a.mtime.nanoseconds == b.mtime.nanoseconds and a.ctime.nanoseconds == b.ctime.nanoseconds;
}

test "sheet destination refuses both inputs and their hard links" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths: Paths = .{ .before = "before", .after = "after" };
    try tmp.dir.writeFile(io, .{ .sub_path = paths.before, .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = paths.after, .data = "" });
    for ([_][]const u8{ paths.before, paths.after }) |path| {
        try std.testing.expectError(error.SheetIsInput, checkSheetDestination(io, tmp.dir, paths, path));
    }
    // Zig's Windows I/O backend does not implement hard-link creation yet.
    if (builtin.os.tag != .windows) {
        try tmp.dir.hardLink(paths.after, tmp.dir, "hard-link", io, .{});
        try std.testing.expectError(error.SheetIsInput, checkSheetDestination(io, tmp.dir, paths, "hard-link"));
    }
    try checkSheetDestination(io, tmp.dir, paths, "new-sheet");
}

test "a later load reads a sheet under any spelling or link, and maybe one not yet written" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "sheet", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other", .data = "x" });
    for ([_][]const u8{ "sheet", "./sheet" }) |spelling| {
        try std.testing.expect(readsSheetIn(io, tmp.dir, .{ .before = "other", .after = spelling }, "sheet"));
        try std.testing.expect(readsSheetIn(io, tmp.dir, .{ .before = spelling, .after = "other" }, "./sheet"));
    }
    // Zig's Windows I/O backend does not implement hard-link creation yet.
    if (builtin.os.tag != .windows) {
        try tmp.dir.hardLink("sheet", tmp.dir, "hard-link", io, .{});
        try std.testing.expect(readsSheetIn(io, tmp.dir, .{ .before = "other", .after = "hard-link" }, "sheet"));
    }
    try std.testing.expect(!readsSheetIn(io, tmp.dir, .{ .before = "other", .after = "other" }, "sheet"));
    // A sheet not yet written may become an input that is not found yet.
    try std.testing.expect(readsSheetIn(io, tmp.dir, .{ .before = "other", .after = "./new" }, "new"));
    try std.testing.expect(!readsSheetIn(io, tmp.dir, .{ .before = "other", .after = "sheet" }, "new"));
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
    const sheet: Paths = .{ .before = before, .after = after, .sheet = "never-written.png" };
    try std.testing.expectError(error.FileNotFound, compareFiles(io, allocator, sheet, .{}, &diagnostics));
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
    for (samples) |old| {
        for (samples) |new| {
            var a = try codec.decode(allocator, old, value.max_decode_bytes);
            defer a.deinit();
            var b = try codec.decode(allocator, new, value.max_decode_bytes);
            defer b.deinit();
            const expected = try diff.compare(allocator, .{ .before = a.image, .after = b.image }, .{});
            defer expected.deinit(allocator);

            try tmp.dir.writeFile(io, .{ .sub_path = before_name, .data = old });
            try tmp.dir.writeFile(io, .{ .sub_path = after_name, .data = new });
            var diagnostics: Diagnostics = .{};
            const actual = try compareFiles(io, allocator, paths, .{}, &diagnostics);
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
