//! One request on its way through the run: its strings, its parse, its
//! diagnostics and, once loaded, its decoded pair.
const std = @import("std");
const uidiff = @import("uidiff");
const syntax = @import("../syntax.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Request = syntax.Request;

/// Why one request failed before or during its comparison.
pub const RequestError = uidiff.FileCompareError || uidiff.report.WriteError || syntax.ParseError || error{LineTooLong};

/// One request; it must not move once its load starts.
pub const Job = struct {
    /// Request strings and the scanner's nesting stack, until the request is
    /// answered. A fresh arena per request costs one allocation and less code
    /// than reset.
    strings: std.heap.ArenaAllocator,
    parsed: RequestError!Request,
    diagnostics: uidiff.Diagnostics = .{},
    outcome: Outcome = .pending,

    /// Where the request's load stands; a loaded request holds its decoded pair.
    const Outcome = union(enum) {
        pending,
        loaded: uidiff.command.Loaded,
        failed: RequestError,
    };

    /// A job that owns strings and holds parsed until it is loaded.
    pub fn init(strings: std.heap.ArenaAllocator, parsed: RequestError!Request) Job {
        return .{ .strings = strings, .parsed = parsed };
    }

    /// Releases the decoded pair, if loaded, and the strings.
    pub fn deinit(self: *Job) void {
        switch (self.outcome) {
            .loaded => |*loaded| loaded.deinit(),
            .pending, .failed => {},
        }
        self.strings.deinit();
        self.* = undefined;
    }

    /// Loads the parsed request's pair, recording the outcome.
    pub fn load(self: *Job, io: Io, allocator: Allocator) void {
        std.debug.assert(self.outcome == .pending);
        const item = self.parsed catch |err| {
            self.outcome = .{ .failed = err };
            return;
        };
        // The pair is decoded in place, since the job does not move.
        self.outcome = .{ .loaded = undefined };
        self.outcome.loaded.load(io, allocator, item.paths, item.options, &self.diagnostics) catch |err| {
            self.outcome = .{ .failed = err };
            return;
        };
    }

    /// Whether this request may read the sheet the earlier one writes, so it
    /// must not load until that one is answered.
    pub fn readsSheetOf(self: *const Job, io: Io, earlier: *const Job) bool {
        const item = self.parsed catch return false;
        const earlier_item = earlier.parsed catch return false;
        const sheet = earlier_item.paths.sheet orelse return false;
        return uidiff.command.readsSheet(io, item.paths, sheet);
    }
};

test {
    std.testing.refAllDecls(@This());
}
