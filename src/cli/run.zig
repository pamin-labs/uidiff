//! Runs each request, from the command line or from standard input, and
//! writes one JSON line per request, in order, each flushed so a caller can
//! pipeline. While one request compares and is answered, the next one loads
//! on another thread, when it is already at hand and reads nothing the
//! current one writes.
const std = @import("std");
const builtin = @import("builtin");
const uidiff = @import("uidiff");
const syntax = @import("syntax.zig");
const reuse = @import("reuse.zig");
const sources = @import("run/sources.zig");
const Status = @import("status.zig").Status;
const Io = std.Io;
const Request = syntax.Request;
const Job = @import("run/job.zig").Job;
const Answers = @import("run/answers.zig").Answers;

/// The longest input line, without its newline; a longer one is answered
/// with `LineTooLong` and skipped.
const max_line_bytes = sources.max_line_bytes;

/// The smallest input buffer `lines` reads from: a line of max_line_bytes
/// and its newline.
pub const line_buffer_bytes = sources.line_buffer_bytes;

/// Failures that end a run of input lines: reading the input or writing
/// the output. A run of listed requests fails only on output.
pub const Error = error{ReadFailed} || Io.Writer.Error;

/// Answers every request on output, comparing through blocks, and returns
/// the worst status.
pub fn requests(io: Io, blocks: *reuse.LargeBlocks, list: []const Request, output: *Io.Writer) Io.Writer.Error!Status {
    var source: sources.Listed = .{ .list = list };
    return answerAll(io, blocks, &source, output);
}

/// Answers every line of input on output, comparing through blocks, and
/// returns the worst status. file's buffer must hold at least
/// line_buffer_bytes.
pub fn lines(io: Io, blocks: *reuse.LargeBlocks, file: *Io.File.Reader, output: *Io.Writer) Error!Status {
    std.debug.assert(file.interface.buffer.len >= line_buffer_bytes);
    var source: sources.Lines = .{ .file = file };
    return answerAll(io, blocks, &source, output);
}

/// Answers each request source takes, in order. source is a
/// *sources.Listed or a *sources.Lines: ready says whether take would return
/// without waiting on the caller, and take fills a job or returns false at
/// the end. While one
/// request is answered, the next is taken if ready and loaded on another
/// thread, unless it may read the sheet the answered one writes; two job
/// slots hold them. blocks is thread safe, so both allocate through it.
fn answerAll(io: Io, blocks: *reuse.LargeBlocks, source: anytype, output: *Io.Writer) !Status {
    const Source = std.meta.Child(@TypeOf(source));
    if (!@hasDecl(Source, "ready"))
        @compileError("a request source must provide ready() returning bool");
    if (!@hasDecl(Source, "take"))
        @compileError("a request source must provide take(blocks, job) returning an error union of bool");
    const allocator = blocks.allocator();
    var answers: Answers = .init(allocator, output);
    defer answers.deinit();
    var jobs: [2]Job = undefined;
    var current = &jobs[0];
    if (!try source.take(blocks, current)) return answers.worst;
    current.load(io, allocator);
    while (true) {
        const spare = if (current == &jobs[0]) &jobs[1] else &jobs[0];
        var next: ?*Job = null;
        var ended = false;
        var loading: ?Io.Future(void) = null;
        if (source.ready()) {
            const taken = source.take(blocks, spare) catch |err| {
                // The current request is answered before the failure ends the
                // run. Lines.ready answers true only when take needs no read
                // that can fail, so this guards a future source.
                defer current.deinit();
                try answers.answer(io, current);
                return err;
            };
            if (taken) {
                next = spare;
                // Without a thread to spare, the next request loads after this answer.
                if (!spare.readsSheetOf(io, current)) loading = io.concurrent(Job.load, .{ spare, io, allocator }) catch null;
            } else ended = true;
        }
        const answered = answers.answer(io, current);
        current.deinit();
        if (loading) |*future| future.await(io);
        answered catch |err| {
            if (next) |job| job.deinit();
            return err;
        };
        if (next == null and !ended and try source.take(blocks, spare)) next = spare;
        current = next orelse return answers.worst;
        if (loading == null) current.load(io, allocator);
    }
}

test "input lines are answered in order and the worst status wins" {
    const io = std.testing.io;
    const long: [max_line_bytes + 1]u8 = @splat('x');
    // The first long line and its newline overflow the buffer; the last one,
    // with no newline, fills it exactly and is refused by its length.
    var text: Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    try std.json.Stringify.value(.{ .before = "missing-before.png", .after = "b.png" }, .{}, &text.writer);
    try text.writer.writeAll("\n" ++ long ++ "\nnot json\n");
    try std.json.Stringify.value(.{ .before = "a", .after = "b", .scale = "0" }, .{}, &text.writer);
    try text.writer.writeAll("\n" ++ long);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "lines", .data = text.written() });
    const file = try tmp.dir.openFile(io, "lines", .{});
    defer file.close(io);
    var buffer: [line_buffer_bytes]u8 = undefined;
    var input = file.readerStreaming(io, &buffer);
    var blocks: reuse.LargeBlocks = .{ .io = io, .backing = std.testing.allocator };
    defer blocks.deinit();
    var output: Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const status = try lines(io, &blocks, &input, &output.writer);
    try std.testing.expectEqual(Status.failed, status);
    try @import("run/answer_lines.zig").expectFailures(&.{
        .{ .@"error" = "FileNotFound", .path = "missing-before.png" },
        .{ .@"error" = "LineTooLong" },
        .{ .@"error" = "InvalidInput" },
        .{ .@"error" = "InvalidScale" },
        .{ .@"error" = "LineTooLong" },
    }, output.written());
}

test "command line requests are answered in order" {
    var blocks: reuse.LargeBlocks = .{ .io = std.testing.io, .backing = std.testing.allocator };
    defer blocks.deinit();
    var output: Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const list = [_]Request{
        .{ .paths = .{ .before = "missing-a.png", .after = "b.png" } },
        .{ .paths = .{ .before = "missing-c.png", .after = "d.png" } },
    };
    const status = try requests(std.testing.io, &blocks, &list, &output.writer);
    try std.testing.expectEqual(Status.failed, status);
    try @import("run/answer_lines.zig").expectFailures(&.{
        .{ .@"error" = "FileNotFound", .path = "missing-a.png" },
        .{ .@"error" = "FileNotFound", .path = "missing-c.png" },
    }, output.written());
}

test "a caller that waits for each answer before the next line is answered" {
    // Windows has no poll, so its loop never reads a pipe early.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Line = struct { before: []const u8, after: []const u8 };
    // Plays a caller that writes each line only once the one before is answered.
    const LockStep = struct {
        io: Io,
        requests: Io.File,
        answers: Io.File,
        lines: []const Line,
        received: Io.Writer.Allocating,

        fn run(self: *@This()) !void {
            defer self.requests.close(self.io);
            var request_buffer: [256]u8 = undefined;
            var request_writer = self.requests.writerStreaming(self.io, &request_buffer);
            var buffer: [256]u8 = undefined;
            var answers = self.answers.readerStreaming(self.io, &buffer);
            for (self.lines) |line| {
                try std.json.Stringify.value(line, .{}, &request_writer.interface);
                try request_writer.interface.writeByte('\n');
                try request_writer.interface.flush();
                try self.received.writer.writeAll(try answers.interface.takeDelimiterInclusive('\n'));
            }
        }
    };
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const requests_pipe = try Io.Threaded.pipe2(.{});
    const answers_pipe = try Io.Threaded.pipe2(.{});
    const blocking: Io.File.Flags = .{ .nonblocking = false };
    const input_file: Io.File = .{ .handle = requests_pipe[0], .flags = blocking };
    defer input_file.close(io);
    const output_file: Io.File = .{ .handle = answers_pipe[1], .flags = blocking };
    defer output_file.close(io);
    var caller: LockStep = .{
        .io = io,
        .requests = .{ .handle = requests_pipe[1], .flags = blocking },
        .answers = .{ .handle = answers_pipe[0], .flags = blocking },
        .lines = &.{ .{ .before = "missing-a.png", .after = "b.png" }, .{ .before = "missing-c.png", .after = "d.png" } },
        .received = .init(allocator),
    };
    defer caller.answers.close(io);
    defer caller.received.deinit();
    const thread = try std.Thread.spawn(.{}, LockStep.run, .{&caller});
    var input_buffer: [line_buffer_bytes]u8 = undefined;
    var input = input_file.readerStreaming(io, &input_buffer);
    var output_buffer: [256]u8 = undefined;
    var output = output_file.writerStreaming(io, &output_buffer);
    var blocks: reuse.LargeBlocks = .{ .io = io, .backing = allocator };
    defer blocks.deinit();
    // If the loop waited for the second line before answering the first,
    // neither side would go on and the test would hang.
    const status = lines(io, &blocks, &input, &output.interface);
    thread.join();
    try std.testing.expectEqual(Status.failed, try status);
    try @import("run/answer_lines.zig").expectFailures(&.{
        .{ .@"error" = "FileNotFound", .path = "missing-a.png" },
        .{ .@"error" = "FileNotFound", .path = "missing-c.png" },
    }, caller.received.written());
}

test "a request reading the sheet the request before it writes waits for it" {
    const line = struct {
        /// Writes one request line for paths, as a caller would, leaving out
        /// a missing sheet.
        fn write(output: *Io.Writer, before: []const u8, after: []const u8, sheet: ?[]const u8) !void {
            try std.json.Stringify.value(.{ .before = before, .after = after, .annotate = sheet }, .{ .emit_null_optional_fields = false }, output);
            try output.writeByte('\n');
        }
    };
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pixels: [16]uidiff.Pixel = @splat(.{ 100, 120, 80, 255 });
    var image: Io.Writer.Allocating = .init(allocator);
    defer image.deinit();
    try uidiff.encodePng(allocator, .{ .width = 4, .height = 4, .pixels = &pixels }, &image.writer);
    try tmp.dir.writeFile(io, .{ .sub_path = "capture.png", .data = image.written() });
    const capture = try tmp.dir.realPathFileAlloc(io, "capture.png", allocator);
    defer allocator.free(capture);
    const dir = std.fs.path.dirname(capture).?;
    const sheet = try std.fs.path.join(allocator, &.{ dir, "sheet.png" });
    defer allocator.free(sheet);
    const stale = try std.fs.path.join(allocator, &.{ dir, "stale.png" });
    defer allocator.free(stale);
    // The next request names the sheet through another spelling.
    const respelled = try std.fs.path.join(allocator, &.{ dir, ".", "sheet.png" });
    defer allocator.free(respelled);
    var text: Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try line.write(&text.writer, capture, capture, sheet);
    try line.write(&text.writer, respelled, stale, null);
    try tmp.dir.writeFile(io, .{ .sub_path = "lines", .data = text.written() });
    try tmp.dir.writeFile(io, .{ .sub_path = "stale.png", .data = image.written() });
    // Read early, the sheet would be missing at first and stale the second
    // time, giving a failure or no change; read in turn it is a new sheet,
    // which differs from the stale image.
    for (0..2) |_| {
        const file = try tmp.dir.openFile(io, "lines", .{});
        defer file.close(io);
        var buffer: [line_buffer_bytes]u8 = undefined;
        var input = file.readerStreaming(io, &buffer);
        var blocks: reuse.LargeBlocks = .{ .io = io, .backing = allocator };
        defer blocks.deinit();
        var output: Io.Writer.Allocating = .init(allocator);
        defer output.deinit();
        _ = try lines(io, &blocks, &input, &output.writer);
        var replies = std.mem.splitScalar(u8, output.written(), '\n');
        for ([_]Status{ .unchanged, .changed }) |expected| {
            const answer = try std.json.parseFromSlice(struct { status: Status }, allocator, replies.next().?, .{ .ignore_unknown_fields = true });
            defer answer.deinit();
            try std.testing.expectEqual(expected, answer.value.status);
        }
        // The second pass starts from a stale sheet.
        try tmp.dir.writeFile(io, .{ .sub_path = "sheet.png", .data = image.written() });
    }
}

test {
    std.testing.refAllDecls(@This());
}
