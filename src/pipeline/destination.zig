//! Keeps the sheet from replacing an input: refuses a destination that is an
//! input or a directory, and tells whether a load may read a sheet.
const std = @import("std");
const builtin = @import("builtin");
const value = @import("../value.zig");
const types = @import("types.zig");
const Io = std.Io;
const Paths = types.Paths;
const Side = value.Side;

/// Failures checking the sheet's destination before anything is read.
pub const Error = Io.Dir.StatFileError || error{ IsDir, SheetIsInput };

/// A directory cannot be replaced by the sheet (the atomic replace reports it
/// only as Unexpected), and a sheet path naming an input would replace that
/// capture, so both are refused before anything is read or written. A link to
/// an input is refused too: the user named an input, almost surely by mistake.
pub fn check(io: Io, dir: Io.Dir, paths: Paths, sheet_path: []const u8) Error!void {
    const sheet_stat = dir.statFile(io, sheet_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |other| return other,
    };
    if (sheet_stat.kind == .directory) return error.IsDir;
    if (sheet_stat.kind != .file) return;
    // Loading reports an input it cannot find under the input's own path.
    if (isInput(io, dir, paths, sheet_stat)) return error.SheetIsInput;
}

/// Reports whether loading paths may read the file that writing a sheet to
/// sheet_path replaces or creates, with relative paths resolved against dir: an
/// input is that file under any spelling or link, or the sheet cannot be
/// found and neither can an input, which the sheet may then become.
pub fn readsSheetIn(io: Io, dir: Io.Dir, paths: Paths, sheet_path: []const u8) bool {
    const sheet_stat = dir.statFile(io, sheet_path, .{}) catch |err| {
        // A missing sheet is created; an input not found may name it.
        if (err != error.FileNotFound) return true;
        for (std.enums.values(Side)) |side| {
            _ = dir.statFile(io, inputPath(paths, side), .{}) catch return true;
        }
        return false;
    };
    return isInput(io, dir, paths, sheet_stat);
}

/// Whether either input, as found now, is file; an input not found is not.
fn isInput(io: Io, dir: Io.Dir, paths: Paths, file: Io.File.Stat) bool {
    for (std.enums.values(Side)) |side| {
        const input = dir.statFile(io, inputPath(paths, side), .{}) catch continue;
        if (sameFile(input, file)) return true;
    }
    return false;
}

fn inputPath(paths: Paths, side: Side) []const u8 {
    return switch (side) {
        .before => paths.before,
        .after => paths.after,
    };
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
    for (std.enums.values(Side)) |side| {
        try std.testing.expectError(error.SheetIsInput, check(io, tmp.dir, paths, inputPath(paths, side)));
    }
    // Zig's Windows I/O backend does not implement hard-link creation yet.
    if (builtin.os.tag != .windows) {
        try tmp.dir.hardLink(paths.after, tmp.dir, "hard-link", io, .{});
        try std.testing.expectError(error.SheetIsInput, check(io, tmp.dir, paths, "hard-link"));
    }
    try check(io, tmp.dir, paths, "new-sheet");
}

test "a later load reads a sheet under any spelling or link, and maybe one not yet written" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "sheet", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other", .data = "x" });
    const Case = struct { paths: Paths, sheet: []const u8, reads: bool };
    for ([_]Case{
        .{ .paths = .{ .before = "other", .after = "sheet" }, .sheet = "sheet", .reads = true },
        .{ .paths = .{ .before = "sheet", .after = "other" }, .sheet = "./sheet", .reads = true },
        .{ .paths = .{ .before = "other", .after = "./sheet" }, .sheet = "sheet", .reads = true },
        .{ .paths = .{ .before = "./sheet", .after = "other" }, .sheet = "./sheet", .reads = true },
        .{ .paths = .{ .before = "other", .after = "other" }, .sheet = "sheet", .reads = false },
        // A sheet not yet written may become an input that is not found yet.
        .{ .paths = .{ .before = "other", .after = "./new" }, .sheet = "new", .reads = true },
        .{ .paths = .{ .before = "other", .after = "sheet" }, .sheet = "new", .reads = false },
    }) |case| try std.testing.expectEqual(case.reads, readsSheetIn(io, tmp.dir, case.paths, case.sheet));
    // Zig's Windows I/O backend does not implement hard-link creation yet.
    if (builtin.os.tag != .windows) {
        try tmp.dir.hardLink("sheet", tmp.dir, "hard-link", io, .{});
        try std.testing.expect(readsSheetIn(io, tmp.dir, .{ .before = "other", .after = "hard-link" }, "sheet"));
    }
}

test {
    std.testing.refAllDecls(@This());
}
