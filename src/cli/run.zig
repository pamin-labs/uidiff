//! Runs each request, from the command line or from standard input, and
//! writes one JSON line per request, in order, each flushed so a caller can
//! pipeline. While one request compares and is answered, the next one loads
//! on another thread, when it is already at hand and reads nothing the
//! current one writes.
const std = @import("std");
const builtin = @import("builtin");
const uidiff = @import("uidiff");
const request = @import("request.zig");
const reuse = @import("reuse.zig");
const Status = @import("status.zig").Status;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Request = request.Request;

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
const Failed = struct {
    status: u8 = @backingInt(Status.failed),
    @"error": []const u8,
    /// The input or sheet path that caused the failure, if one did.
    path: ?[]const u8 = null,
};

/// Why one request failed before or during its comparison.
const RequestError = uidiff.FileCompareError || uidiff.report.WriteError || request.ParseError || error{LineTooLong};

/// Failures that end a run of input lines: reading the input or writing
/// the output. A run of listed requests fails only on output.
pub const Error = error{ReadFailed} || Io.Writer.Error;

/// One request on its way through the loop: its strings, its parse, its
/// diagnostics and, once loaded, its decoded pair. It must not move once
/// its load starts.
const Job = struct {
    /// Request strings and the scanner's nesting stack, until the request is
    /// answered. A fresh arena per request costs one allocation and less code
    /// than reset.
    strings: std.heap.ArenaAllocator,
    parsed: RequestError!Request,
    diagnostics: uidiff.Diagnostics = .{},
    /// Whether this is the run's last request, which blocks is told when
    /// the request starts loading in turn or is answered.
    last: bool = false,
    /// Holds the decoded pair once outcome is .loaded.
    loaded: uidiff.command.Loaded = undefined,
    outcome: Outcome = .pending,

    const Outcome = union(enum) {
        pending,
        loaded,
        failed: RequestError,
    };

    fn init(strings: std.heap.ArenaAllocator, parsed: RequestError!Request) Job {
        return .{ .strings = strings, .parsed = parsed };
    }

    fn deinit(self: *Job) void {
        if (self.outcome == .loaded) self.loaded.deinit();
        self.strings.deinit();
        self.* = undefined;
    }

    /// Loads the parsed request's pair, recording the outcome.
    fn load(self: *Job, io: Io, allocator: Allocator) void {
        std.debug.assert(self.outcome == .pending);
        const item = self.parsed catch |err| {
            self.outcome = .{ .failed = err };
            return;
        };
        self.loaded.load(io, allocator, item.paths, item.options, &self.diagnostics) catch |err| {
            self.outcome = .{ .failed = err };
            return;
        };
        self.outcome = .loaded;
    }

    /// Whether this request may read the sheet the earlier one writes, so it
    /// must not load until that one is answered.
    fn readsSheetOf(self: *const Job, io: Io, earlier: *const Job) bool {
        const item = self.parsed catch return false;
        const earlier_item = earlier.parsed catch return false;
        const sheet = earlier_item.paths.sheet orelse return false;
        return uidiff.command.readsSheet(io, item.paths, sheet);
    }
};

/// The requests given on the command line, taken in order.
const Listed = struct {
    list: []const Request,
    taken: usize = 0,

    /// A listed request is always at hand.
    fn ready(_: *Listed) bool {
        return true;
    }

    /// Takes the next request into job, noting whether it is the last, or
    /// returns false when none is left.
    fn take(self: *Listed, blocks: *reuse.LargeBlocks, job: *Job) error{}!bool {
        if (self.taken == self.list.len) return false;
        job.* = .init(.init(blocks.allocator()), self.list[self.taken]);
        self.taken += 1;
        job.last = self.taken == self.list.len;
        return true;
    }
};

/// The request lines of an input file. Its buffer must hold a line of
/// max_line_bytes and its newline.
const Lines = struct {
    file: *Io.File.Reader,

    /// Whether the next line can be taken without reading: a whole line is
    /// buffered, or one read that returns at once completes it or meets the
    /// end. An over-long line and a failed read are not ready, so taking
    /// them, which may wait or fail, comes after the current answer.
    fn ready(self: *Lines) bool {
        const input = &self.file.interface;
        if (hasLine(input)) return true;
        if (input.bufferedLen() == input.buffer.len or !readable(self.file)) return false;
        input.fillMore() catch |err| return err == error.EndOfStream;
        return hasLine(input);
    }

    /// Reads and parses the next line into job, noting whether it is the
    /// last, or returns false at the end of input.
    fn take(self: *Lines, blocks: *reuse.LargeBlocks, job: *Job) Error!bool {
        const input = &self.file.interface;
        const line: RequestError![]const u8 = if (input.takeDelimiter('\n')) |taken| taken orelse return false else |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
            error.StreamTooLong => skipped: {
                try skipLine(input);
                break :skipped error.LineTooLong;
            },
        };
        var strings: std.heap.ArenaAllocator = .init(blocks.allocator());
        const parsed: RequestError!Request = if (line) |text| parsed: {
            if (text.len > max_line_bytes) break :parsed error.LineTooLong;
            break :parsed request.parseLine(strings.allocator(), text);
        } else |err| err;
        job.* = .init(strings, parsed);
        // The request does not borrow the line, so probing may refill the buffer.
        job.last = atEnd(self.file);
        return true;
    }
};

/// Writes one line per request and keeps the worst status. Its report
/// buffer is reused from request to request.
const Answers = struct {
    allocator: Allocator,
    output: *Io.Writer,
    report: Io.Writer.Allocating,
    worst: Status = .unchanged,

    fn init(allocator: Allocator, output: *Io.Writer) Answers {
        return .{ .allocator = allocator, .output = output, .report = .init(allocator) };
    }

    fn deinit(self: *Answers) void {
        self.report.deinit();
    }

    /// Compares a loaded request, or reports why it has nothing to compare,
    /// and writes its line.
    fn answer(self: *Answers, job: *Job) Io.Writer.Error!void {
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
        const result = try job.loaded.finish(&job.diagnostics);
        defer result.deinit(self.allocator);
        uidiff.report.write(result.findings(), result.canvas(), &self.report.writer) catch |err| switch (err) {
            // The report buffer fails only when it cannot grow.
            error.WriteFailed => return error.OutOfMemory,
            error.InvalidRegionBox, error.InvalidRegionNumber, error.InvalidMove, error.InvalidRevealed => |invalid| return invalid,
        };
        return Status.of(result);
    }
};

/// The longest input line, without its newline; a longer one is answered
/// with `LineTooLong` and skipped.
pub const max_line_bytes = 64 * 1024;

const output_options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };

/// Answers every request on output, comparing through blocks, and returns
/// the worst status.
pub fn requests(io: Io, blocks: *reuse.LargeBlocks, list: []const Request, output: *Io.Writer) Io.Writer.Error!Status {
    var source: Listed = .{ .list = list };
    return answerAll(io, blocks, &source, output);
}

/// Answers every line of input on output, comparing through blocks, and
/// returns the worst status. input's buffer must hold a line of
/// max_line_bytes and its newline.
pub fn lines(io: Io, blocks: *reuse.LargeBlocks, file: *Io.File.Reader, output: *Io.Writer) Error!Status {
    std.debug.assert(file.interface.buffer.len > max_line_bytes);
    var source: Lines = .{ .file = file };
    return answerAll(io, blocks, &source, output);
}

/// Answers each request source takes, in order. source is a *Listed or a
/// *Lines: ready says whether take would return without waiting on the
/// caller, and take fills a job or returns false at the end. While one
/// request is answered, the next is taken if ready and loaded on another
/// thread, unless it may read the sheet the answered one writes; two job
/// slots hold them. blocks is thread safe, so both allocate through it; it
/// is told of the last request when that request loads in turn or, if it
/// loaded early, when it is answered.
fn answerAll(io: Io, blocks: *reuse.LargeBlocks, source: anytype, output: *Io.Writer) !Status {
    const allocator = blocks.allocator();
    var answers: Answers = .init(allocator, output);
    defer answers.deinit();
    var jobs: [2]Job = undefined;
    var current = &jobs[0];
    if (!try source.take(blocks, current)) return answers.worst;
    loadInTurn(io, blocks, current);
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
                try answers.answer(current);
                return err;
            };
            if (taken) {
                next = spare;
                // Without a thread to spare, the next request loads after this answer.
                if (!spare.readsSheetOf(io, current)) loading = io.concurrent(Job.load, .{ spare, io, allocator }) catch null;
            } else ended = true;
        }
        if (current.last) blocks.startLast();
        const answered = answers.answer(current);
        current.deinit();
        if (loading) |*future| future.await(io);
        answered catch |err| {
            if (next) |job| job.deinit();
            return err;
        };
        if (next == null and !ended and try source.take(blocks, spare)) next = spare;
        current = next orelse return answers.worst;
        if (loading == null) loadInTurn(io, blocks, current);
    }
}

/// Loads job on this thread, telling blocks first when it is the last request.
fn loadInTurn(io: Io, blocks: *reuse.LargeBlocks, job: *Job) void {
    if (job.last) blocks.startLast();
    job.load(io, blocks.allocator());
}

/// Whether input has no line left, known without waiting: nothing is
/// buffered, the file is ready to read, and reading it gives its end. A pipe
/// still open with nothing written counts as more to come, as does a pipe on
/// Windows, where readiness is not checked. A failed read counts as more to
/// come too: the next line's read meets the failure and reports it.
fn atEnd(file: *Io.File.Reader) bool {
    if (file.interface.bufferedLen() != 0 or !readable(file)) return false;
    file.interface.fillMore() catch |err| return err == error.EndOfStream;
    return false;
}

/// Whether reading the file would return at once, with data or its end.
fn readable(file: *Io.File.Reader) bool {
    if (builtin.os.tag == .windows) {
        // A disk file's read returns at once; anything else may wait, and
        // Windows has no poll to ask.
        const stat = file.file.stat(file.io) catch return false;
        return stat.kind == .file;
    }
    var fds = [_]std.posix.pollfd{.{ .fd = file.file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    // A failed check cannot say the input ended, so more may come.
    _ = std.posix.poll(&fds, 0) catch return false;
    // Only data or a hang-up promises a read that returns at once; a device
    // poll cannot check reports POLLNVAL, and reading it may wait.
    return fds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP) != 0;
}

fn hasLine(input: *Io.Reader) bool {
    return std.mem.indexOfScalar(u8, input.buffered(), '\n') != null;
}

/// Discards the rest of an over-long line.
fn skipLine(input: *Io.Reader) error{ReadFailed}!void {
    _ = input.discardDelimiterInclusive('\n') catch |err| switch (err) {
        error.EndOfStream => return,
        error.ReadFailed => return error.ReadFailed,
    };
}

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

/// Writes one request line for paths, as a caller would.
fn writeRequest(output: *Io.Writer, before: []const u8, after: []const u8, sheet: ?[]const u8) !void {
    try std.json.Stringify.value(.{ .before = before, .after = after, .annotate = sheet }, output_options, output);
    try output.writeByte('\n');
}

fn expectLine(comptime expected: []const u8, line: []const u8) !void {
    try std.testing.expectEqualStrings(expected ++ "\n", line);
}

test "answer lines carry the status, the raw report or the error and path" {
    var output: Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try writeReported(&output.writer, .changed, "{\"version\":1}\n");
    try expectLine("{\"status\":1,\"report\":{\"version\":1}}", output.written());
    output.clearRetainingCapacity();
    try writeFailed(&output.writer, error.FileNotFound, "dir/\"a\".png");
    try expectLine("{\"status\":2,\"error\":\"FileNotFound\",\"path\":\"dir/\\\"a\\\".png\"}", output.written());
    output.clearRetainingCapacity();
    try writeFailed(&output.writer, error.InvalidInput, null);
    try expectLine("{\"status\":2,\"error\":\"InvalidInput\"}", output.written());
}

test "input lines are answered in order, the worst status wins and the last line is marked" {
    const io = std.testing.io;
    const long: [max_line_bytes + 1]u8 = @splat('x');
    // The first long line and its newline overflow the buffer; the last one,
    // with no newline, fills it exactly and is refused by its length.
    const text = "{\"before\":\"missing-before.png\",\"after\":\"b.png\"}\n" ++ long ++ "\nnot json\n{\"before\":\"a\",\"after\":\"b\",\"scale\":\"0\"}\n" ++ long;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "lines", .data = text });
    const file = try tmp.dir.openFile(io, "lines", .{});
    defer file.close(io);
    var buffer: [max_line_bytes + 1]u8 = undefined;
    var input = file.readerStreaming(io, &buffer);
    var blocks: reuse.LargeBlocks = .{ .io = io, .backing = std.testing.allocator };
    defer blocks.deinit();
    var output: Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const status = try lines(io, &blocks, &input, &output.writer);
    try std.testing.expectEqual(Status.failed, status);
    try std.testing.expect(blocks.last);
    try expectLine(
        \\{"status":2,"error":"FileNotFound","path":"missing-before.png"}
        \\{"status":2,"error":"LineTooLong"}
        \\{"status":2,"error":"InvalidInput"}
        \\{"status":2,"error":"InvalidScale"}
        \\{"status":2,"error":"LineTooLong"}
    , output.written());
}

test "input is at its end only once the last line is taken" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "lines", .data = "a\nb" });
    const file = try tmp.dir.openFile(io, "lines", .{});
    defer file.close(io);
    var buffer: [16]u8 = undefined;
    var input = file.readerStreaming(io, &buffer);
    try std.testing.expectEqualStrings("a", (try input.interface.takeDelimiter('\n')).?);
    try std.testing.expect(!atEnd(&input));
    try std.testing.expectEqualStrings("b", (try input.interface.takeDelimiter('\n')).?);
    try std.testing.expect(atEnd(&input));
}

test "command line requests are answered in order and the last is marked" {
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
    try std.testing.expect(blocks.last);
    try expectLine(
        \\{"status":2,"error":"FileNotFound","path":"missing-a.png"}
        \\{"status":2,"error":"FileNotFound","path":"missing-c.png"}
    , output.written());
}

test "a caller that waits for each answer before the next line is answered" {
    // Windows has no poll, so its loop never reads a pipe early.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // Plays a caller that writes each line only once the one before is answered.
    const LockStep = struct {
        io: Io,
        requests: Io.File,
        answers: Io.File,
        lines: []const []const u8,
        received: Io.Writer.Allocating,

        fn run(self: *@This()) !void {
            defer self.requests.close(self.io);
            var buffer: [256]u8 = undefined;
            var answers = self.answers.readerStreaming(self.io, &buffer);
            for (self.lines) |line| {
                try self.requests.writeStreamingAll(self.io, line);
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
        .lines = &.{ "{\"before\":\"missing-a.png\",\"after\":\"b.png\"}\n", "{\"before\":\"missing-c.png\",\"after\":\"d.png\"}\n" },
        .received = .init(allocator),
    };
    defer caller.answers.close(io);
    defer caller.received.deinit();
    const thread = try std.Thread.spawn(.{}, LockStep.run, .{&caller});
    var input_buffer: [max_line_bytes + 1]u8 = undefined;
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
    try expectLine(
        \\{"status":2,"error":"FileNotFound","path":"missing-a.png"}
        \\{"status":2,"error":"FileNotFound","path":"missing-c.png"}
    , caller.received.written());
}

test "a request reading the sheet the request before it writes waits for it" {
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
    try writeRequest(&text.writer, capture, capture, sheet);
    try writeRequest(&text.writer, respelled, stale, null);
    try tmp.dir.writeFile(io, .{ .sub_path = "lines", .data = text.written() });
    try tmp.dir.writeFile(io, .{ .sub_path = "stale.png", .data = image.written() });
    // Read early, the sheet would be missing at first and stale the second
    // time, giving a failure or no change; read in turn it is a new sheet,
    // which differs from the stale image.
    for (0..2) |_| {
        const file = try tmp.dir.openFile(io, "lines", .{});
        defer file.close(io);
        var buffer: [max_line_bytes + 1]u8 = undefined;
        var input = file.readerStreaming(io, &buffer);
        var blocks: reuse.LargeBlocks = .{ .io = io, .backing = allocator };
        defer blocks.deinit();
        var output: Io.Writer.Allocating = .init(allocator);
        defer output.deinit();
        _ = try lines(io, &blocks, &input, &output.writer);
        var answers = std.mem.splitScalar(u8, output.written(), '\n');
        for ([_]Status{ .unchanged, .changed }) |expected| {
            const answer = try std.json.parseFromSlice(struct { status: u8 }, allocator, answers.next().?, .{ .ignore_unknown_fields = true });
            defer answer.deinit();
            try std.testing.expectEqual(@backingInt(expected), answer.value.status);
        }
        // The second pass starts from a stale sheet.
        try tmp.dir.writeFile(io, .{ .sub_path = "sheet.png", .data = image.written() });
    }
}

test {
    std.testing.refAllDecls(@This());
}
