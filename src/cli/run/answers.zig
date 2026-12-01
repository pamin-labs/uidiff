//! The line each request is answered with: its status and raw report, or
//! the error and the path it concerns, and the worst status of the run.
const std = @import("std");
const uidiff = @import("uidiff");
const Status = @import("../status.zig").Status;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Job = @import("job.zig").Job;
const RequestError = @import("job.zig").RequestError;

/// JSON already written by the report module, echoed unchanged so its bytes
/// equal `uidiff.report.write`'s.
const RawJson = struct {
    json: []const u8,

    pub fn jsonStringify(self: RawJson, writer: *std.json.Stringify) std.Io.Writer.Error!void {
        try writer.beginWriteRaw();
        try writer.writer.writeAll(self.json);
        writer.endWriteRaw();
    }
};

/// A compared pair and its report.
const Reported = struct {
    status: u8,
    report: RawJson,
};

/// A request that failed; `error` is the library's or the request line's
/// error name.
pub const Failed = struct {
    status: u8 = @backingInt(Status.failed),
    @"error": []const u8,
    /// The input or sheet path that caused the failure, if one did.
    path: ?[]const u8 = null,
};

/// Writes one line per request and keeps the worst status. Its report
/// buffer is reused from request to request.
pub const Answers = struct {
    allocator: Allocator,
    output: *Io.Writer,
    report: Io.Writer.Allocating,
    worst: Status = .unchanged,

    /// Answers on output; the report buffer grows through allocator.
    pub fn init(allocator: Allocator, output: *Io.Writer) Answers {
        return .{ .allocator = allocator, .output = output, .report = .init(allocator) };
    }

    /// Releases the report buffer.
    pub fn deinit(self: *Answers) void {
        self.report.deinit();
        self.* = undefined;
    }

    /// Compares a loaded request, or reports why it has nothing to compare,
    /// and writes its line.
    pub fn answer(self: *Answers, job: *Job) Io.Writer.Error!void {
        self.report.clearRetainingCapacity();
        const status = if (self.compare(job)) |status| reported: {
            try writeReported(self.output, status, self.report.written());
            break :reported status;
        } else |err| failed: {
            try writeFailed(self.output, err, job.diagnostics.path);
            break :failed .failed;
        };
        try self.output.flush();
        self.worst = self.worst.worst(status);
    }

    /// Compares a loaded request's pair and writes its report to the report buffer.
    fn compare(self: *Answers, job: *Job) RequestError!Status {
        switch (job.outcome) {
            // The loop loads every request before answering it.
            .pending => unreachable,
            .failed => |err| return err,
            .loaded => {},
        }
        var result = try job.loaded.compare(&job.diagnostics);
        defer result.deinit(self.allocator);
        uidiff.report.write(result.findings(), result.canvas(), &self.report.writer) catch |err| switch (err) {
            // The report buffer fails only when it cannot grow.
            error.WriteFailed => return error.OutOfMemory,
            error.InvalidRegionBox, error.InvalidRegionNumber, error.InvalidMove, error.InvalidRevealed, error.InvalidScale => |invalid| return invalid,
        };
        return Status.of(result);
    }
};

/// Leaves out null fields, as every line the command writes does.
const output_options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
fn writeReported(output: *Io.Writer, status: Status, report: []const u8) Io.Writer.Error!void {
    // The report ends with a newline; the answer line ends after it.
    std.debug.assert(std.mem.endsWith(u8, report, "\n"));
    try std.json.Stringify.value(Reported{ .status = @backingInt(status), .report = .{ .json = report[0 .. report.len - 1] } }, output_options, output);
    try output.writeByte('\n');
}

noinline fn writeFailed(output: *Io.Writer, err: RequestError, path: ?[]const u8) Io.Writer.Error!void {
    @branchHint(.cold);
    try std.json.Stringify.value(Failed{ .@"error" = @errorName(err), .path = path }, output_options, output);
    try output.writeByte('\n');
}

test "answer lines carry the status, the raw report or the error and path" {
    const allocator = std.testing.allocator;
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    // The report is echoed raw, so its bytes are what is checked.
    try writeReported(&output.writer, .changed, "{\"version\":1}\n");
    try std.testing.expectEqualStrings("{\"status\":1,\"report\":{\"version\":1}}\n", output.written());
    output.clearRetainingCapacity();
    const expected = [_]Failed{
        .{ .@"error" = "FileNotFound", .path = "dir/\"a\".png" },
        .{ .@"error" = "InvalidInput" },
    };
    try writeFailed(&output.writer, error.FileNotFound, expected[0].path);
    try writeFailed(&output.writer, error.InvalidInput, expected[1].path);
    var lines = std.mem.splitScalar(u8, output.written(), '\n');
    for (expected) |want| {
        const line = try std.json.parseFromSlice(Failed, allocator, lines.next().?, .{});
        defer line.deinit();
        try std.testing.expectEqualDeep(want, line.value);
    }
    try std.testing.expectEqualStrings("", lines.rest());
}

test {
    std.testing.refAllDecls(@This());
}
