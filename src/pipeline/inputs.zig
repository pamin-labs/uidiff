//! Opens both inputs of one comparison, preflights the sheet, and decodes the
//! pair, overlapping the two decodes when a worker is available.
const std = @import("std");
const codec = @import("../codec.zig");
const annotate = @import("../annotate.zig");
const types = @import("types.zig");
const sheet_file = @import("sheet_file.zig");
const SharedAllocator = @import("shared_allocator.zig").SharedAllocator;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Paths = types.Paths;
const Diagnostics = types.Diagnostics;

/// Both decoded images; each owns its pixels.
pub const DecodedPair = struct { before: codec.Decoded, after: codec.Decoded };

/// The opened inputs of one comparison; the caller of openInputs closes them.
/// after is null when no sheet was requested and after failed to open;
/// decodeInOrder then reports that failure after any failure of before.
pub const Inputs = struct {
    before: codec.FileInput,
    after: ?codec.FileInput,

    /// Closes both handles.
    pub fn close(self: Inputs, io: Io) void {
        self.before.close(io);
        if (self.after) |after| after.close(io);
    }
};

/// Failures opening both inputs and preflighting the sheet.
pub const OpenError = codec.ReadError || codec.DecodeError || sheet_file.DestinationError || error{ EmptySheetPath, SheetTooLarge };

/// Failures reading or decoding either input.
pub const DecodeError = codec.ReadError || codec.DecodeError;

/// Opens both inputs once, for the sheet's preflight and the decode. With a
/// sheet, checks its destination and both headers before any pixels are read.
pub fn openInputs(io: Io, allocator: Allocator, paths: Paths, cap: usize, diagnostics: *Diagnostics) OpenError!Inputs {
    if (paths.sheet) |path| {
        // An empty path names no file, so diagnostics stays null.
        if (path.len == 0) return error.EmptySheetPath;
        diagnostics.path = path;
        try sheet_file.checkSheetDestination(io, .cwd(), paths, path);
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

/// Decodes both inputs through shared, before on the caller while one
/// worker decodes after, and reports a failure of before first.
pub fn loadPair(io: Io, shared: *SharedAllocator, inputs: Inputs, paths: Paths, cap: usize, diagnostics: *Diagnostics) DecodeError!DecodedPair {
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

fn decodeInOrder(io: Io, allocator: Allocator, first: codec.FileInput, second: ?codec.FileInput, paths: Paths, cap: usize, diagnostics: *Diagnostics) DecodeError!DecodedPair {
    diagnostics.path = paths.before;
    var before = try first.decode(io, allocator, cap);
    errdefer before.deinit();
    diagnostics.path = paths.after;
    const after = if (second) |input| try input.decode(io, allocator, cap) else try codec.decodeFile(io, allocator, paths.after, cap);
    return .{ .before = before, .after = after };
}

test {
    std.testing.refAllDecls(@This());
}
