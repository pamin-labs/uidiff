//! Encodes the annotated sheet into a writer, and writes it to a file
//! atomically.
const std = @import("std");
const value = @import("../value.zig");
const codec = @import("../codec.zig");
const diff = @import("../diff.zig");
const annotate = @import("../annotate.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Failures laying out or encoding a streamed comparison sheet.
pub const EncodeError = annotate.RenderError || codec.EncodeError;

/// Failures rendering, encoding or writing the annotated sheet.
pub const WriteError = EncodeError || Io.Dir.CreateFileAtomicError ||
    Io.File.Atomic.ReplaceError || Io.File.Writer.Error;

const write_buffer_bytes = 64 * 1024;

/// Streams a comparison sheet as PNG into a caller-supplied writer,
/// compressing a large sheet's strips concurrently through io as
/// compareFiles does, so both give the same bytes.
pub fn encode(io: Io, allocator: Allocator, pair: value.Pair, findings: value.Findings, output: *Io.Writer) EncodeError!void {
    const sheet = try annotate.SheetRows.init(allocator, pair, findings);
    defer sheet.deinit(allocator);
    try codec.encodePngRows(io, allocator, sheet.size(), sheet, output);
}

/// Renders the sheet of result into a file that replaces path once complete.
pub fn write(io: Io, allocator: Allocator, path: []const u8, pair: value.Pair, result: diff.Comparison) WriteError!void {
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer file.deinit(io);
    // The file writer reads only bytes it has buffered.
    const buffer = try value.allocUnfilled(u8, allocator, write_buffer_bytes);
    defer value.freeUnfilled(u8, allocator, buffer);
    var writer = file.file.writer(io, buffer);
    encode(io, allocator, pair, result.findings(), &writer.interface) catch |err| switch (err) {
        error.WriteFailed => return writer.err orelse err,
        else => |other| return other,
    };
    writer.interface.flush() catch return writer.err orelse error.WriteFailed;
    try file.replace(io);
}

test {
    std.testing.refAllDecls(@This());
}
