//! Opens both inputs of one comparison, preflights the sheet, and decodes the
//! pair, overlapping the two decodes when a worker is available.
const std = @import("std");
const value = @import("../value.zig");
const codec = @import("../codec.zig");
const annotate = @import("../annotate.zig");
const types = @import("types.zig");
const destination = @import("destination.zig");
const SharedAllocator = @import("shared_allocator.zig").SharedAllocator;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Paths = types.Paths;
const Diagnostics = types.Diagnostics;

/// Both decoded images; each owns its pixels.
pub const DecodedPair = struct {
    before: codec.Decoded,
    after: codec.Decoded,

    /// Borrows both images as the pair a comparison takes.
    pub fn pair(self: *const DecodedPair) value.Pair {
        return .{ .before = self.before.image, .after = self.after.image };
    }
};

/// The opened inputs of one comparison; the caller of open closes them.
/// after is null when no sheet was requested and after failed to open;
/// decodeInOrder then reports that failure after any failure of before.
const Opened = struct {
    before: codec.FileInput,
    after: ?codec.FileInput,

    /// Closes both handles.
    pub fn close(self: Opened, io: Io) void {
        self.before.close(io);
        if (self.after) |after| after.close(io);
    }
};

/// Failures opening both inputs and preflighting the sheet.
pub const OpenError = codec.ReadError || codec.DecodeError || destination.Error || error{ EmptySheetPath, SheetTooLarge };

/// Failures reading or decoding either input.
const LoadError = codec.ReadError || codec.DecodeError;

/// Opens both inputs once, for the sheet's preflight and the decode. With a
/// sheet, checks its destination and both headers before any pixels are read.
pub fn open(io: Io, allocator: Allocator, paths: Paths, budget_bytes: usize, diagnostics: *Diagnostics) OpenError!Opened {
    if (paths.sheet) |sheet_path| {
        // An empty path names no file, so diagnostics stays null.
        if (sheet_path.len == 0) return error.EmptySheetPath;
        diagnostics.path = sheet_path;
        try destination.check(io, .cwd(), paths, sheet_path);
    }
    diagnostics.path = paths.before;
    const before = try codec.FileInput.open(io, paths.before);
    errdefer before.close(io);
    const sheet_path = paths.sheet orelse return .{ .before = before, .after = codec.FileInput.open(io, paths.after) catch null };
    const before_size = try before.probe(io, allocator, budget_bytes);
    diagnostics.path = paths.after;
    const after = try codec.FileInput.open(io, paths.after);
    errdefer after.close(io);
    const after_size = try after.probe(io, allocator, budget_bytes);
    diagnostics.path = sheet_path;
    _ = try annotate.minimumSheetSize(.init(.{ .before = before_size, .after = after_size }));
    return .{ .before = before, .after = after };
}

/// Decodes both inputs and reports a failure of before first. When after
/// opened and a worker is available, the caller decodes before while the
/// worker decodes after, both through shared. Otherwise both decode in turn
/// through allocator, after from its path when it did not open.
pub fn decode(io: Io, allocator: Allocator, shared: *SharedAllocator, opened: Opened, paths: Paths, budget_bytes: usize, diagnostics: *Diagnostics) LoadError!DecodedPair {
    diagnostics.path = paths.before;
    const before_input = opened.before;
    const after_input = opened.after orelse
        return decodeInOrder(io, allocator, before_input, null, paths, budget_bytes, diagnostics);
    // The caller decodes before while one worker decodes after. Keep the
    // shared allocator and both handles alive until the task has completed.
    const locked = shared.allocator();
    var worker = io.concurrent(codec.FileInput.decode, .{ after_input, io, locked, budget_bytes }) catch
        return decodeInOrder(io, allocator, before_input, after_input, paths, budget_bytes, diagnostics);
    const before_result = before_input.decode(io, locked, budget_bytes);
    const after_result = worker.await(io);
    var before = before_result catch |err| {
        if (after_result) |image| {
            var unused = image;
            unused.deinit();
        } else |_| {}
        return err;
    };
    errdefer before.deinit();
    diagnostics.path = paths.after;
    return .{ .before = before, .after = try after_result };
}

fn decodeInOrder(io: Io, allocator: Allocator, before_input: codec.FileInput, after_input: ?codec.FileInput, paths: Paths, budget_bytes: usize, diagnostics: *Diagnostics) LoadError!DecodedPair {
    diagnostics.path = paths.before;
    var before = try before_input.decode(io, allocator, budget_bytes);
    errdefer before.deinit();
    diagnostics.path = paths.after;
    const after = if (after_input) |input| try input.decode(io, allocator, budget_bytes) else try codec.decodeFile(io, allocator, paths.after, budget_bytes);
    return .{ .before = before, .after = after };
}

test {
    std.testing.refAllDecls(@This());
}
