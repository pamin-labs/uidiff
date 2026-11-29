//! Writes the annotated sheet atomically, and keeps it from replacing an input.
const std = @import("std");
const builtin = @import("builtin");
const value = @import("../value.zig");
const codec = @import("../codec.zig");
const diff = @import("../diff.zig");
const annotate = @import("../annotate.zig");
const types = @import("types.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Paths = types.Paths;

/// Failures laying out or encoding a streamed comparison sheet.
pub const EncodeError = annotate.RenderError || codec.EncodeError;

/// Failures checking the sheet's destination before anything is read.
pub const DestinationError = Io.Dir.StatFileError || error{ IsDir, SheetIsInput };

/// Failures rendering, encoding or writing the annotated sheet.
pub const WriteError = EncodeError || Io.Dir.CreateFileAtomicError ||
    Io.File.Atomic.ReplaceError || Io.File.Writer.Error;

const write_buffer_bytes = 64 * 1024;

/// Streams a comparison sheet as PNG into a caller-supplied writer,
/// compressing a large sheet's strips concurrently through io as
/// compareFiles does, so both give the same bytes.
pub fn encodeSheet(io: Io, allocator: Allocator, pair: value.Pair, findings: value.Findings, output: *Io.Writer) EncodeError!void {
    const sheet = try annotate.SheetRows.init(allocator, pair, findings);
    defer sheet.deinit(allocator);
    try codec.encodePngRows(io, allocator, sheet.size(), sheet, output);
}

/// Renders the sheet of result into a file that replaces path once complete.
pub fn writeSheet(io: Io, allocator: Allocator, path: []const u8, pair: value.Pair, result: diff.Comparison) WriteError!void {
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer file.deinit(io);
    // The file writer reads only bytes it has buffered.
    const buffer = try value.allocUnfilled(u8, allocator, write_buffer_bytes);
    defer value.freeUnfilled(u8, allocator, buffer);
    var writer = file.file.writer(io, buffer);
    encodeSheet(io, allocator, pair, result.findings(), &writer.interface) catch |err| switch (err) {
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
pub fn checkSheetDestination(io: Io, dir: Io.Dir, paths: Paths, path: []const u8) DestinationError!void {
    const sheet = dir.statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |other| return other,
    };
    if (sheet.kind == .directory) return error.IsDir;
    if (sheet.kind != .file) return;
    // Loading reports an input it cannot find under the input's own path.
    if (isInput(io, dir, paths, sheet)) return error.SheetIsInput;
}

/// Whether loading paths may read the file a sheet written to sheet replaces
/// or creates, resolving relative paths against dir.
pub fn readsSheetIn(io: Io, dir: Io.Dir, paths: Paths, sheet: []const u8) bool {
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

test {
    std.testing.refAllDecls(@This());
}
