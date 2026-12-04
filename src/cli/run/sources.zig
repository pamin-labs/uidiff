//! Where a run's requests come from: the command line's list, or the request
//! lines of an input file, and whether the next one is at hand.
const std = @import("std");
const builtin = @import("builtin");
const syntax = @import("../syntax.zig");
const reuse = @import("../reuse.zig");
const Io = std.Io;
const Job = @import("job.zig").Job;
const RequestError = @import("job.zig").RequestError;
const Request = syntax.Request;

/// The requests given on the command line, taken in order.
pub const Listed = struct {
    list: []const Request,
    taken: usize = 0,

    /// A listed request is always at hand.
    pub fn ready(_: *Listed) bool {
        return true;
    }

    /// Takes the next request into job, or returns false when none is left.
    pub fn take(self: *Listed, blocks: *reuse.LargeBlocks, job: *Job) error{}!bool {
        if (self.taken == self.list.len) return false;
        job.* = .init(.init(blocks.allocator()), self.list[self.taken]);
        self.taken += 1;
        return true;
    }
};

/// The request lines of an input file. Its buffer must hold at least
/// line_buffer_bytes.
pub const Lines = struct {
    file: *Io.File.Reader,

    /// Whether the next line can be taken without reading: a whole line is
    /// buffered, or one read that returns at once completes it or meets the
    /// end. An over-long line and a failed read are not ready, so taking
    /// them, which may wait or fail, comes after the current answer.
    pub fn ready(self: *Lines) bool {
        const input = &self.file.interface;
        if (hasLine(input)) return true;
        if (input.bufferedLen() == input.buffer.len or !readable(self.file)) return false;
        input.fillMore() catch |err| return err == error.EndOfStream;
        return hasLine(input);
    }

    /// Reads and parses the next line into job, or returns false at the end
    /// of input.
    pub fn take(self: *Lines, blocks: *reuse.LargeBlocks, job: *Job) error{ReadFailed}!bool {
        const input = &self.file.interface;
        const line: RequestError![]const u8 = if (input.takeDelimiter(line_end)) |taken| taken orelse return false else |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
            error.StreamTooLong => skipped: {
                try skipLine(input);
                break :skipped error.LineTooLong;
            },
        };
        var strings: std.heap.ArenaAllocator = .init(blocks.allocator());
        const parsed: RequestError!Request = if (line) |text| parsed: {
            if (text.len > max_line_bytes) break :parsed error.LineTooLong;
            break :parsed syntax.parseLine(strings.allocator(), text);
        } else |err| err;
        job.* = .init(strings, parsed);
        return true;
    }
};

/// The longest input line, without its newline; a longer one is answered
/// with `LineTooLong` and skipped.
pub const max_line_bytes = 64 * 1024;

/// The newline that ends each input line.
const line_end: u8 = '\n';

/// The smallest input buffer `Lines` reads from: a line of max_line_bytes
/// and its newline.
pub const line_buffer_bytes = max_line_bytes + @sizeOf(@TypeOf(line_end));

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
    return std.mem.indexOfScalar(u8, input.buffered(), line_end) != null;
}

/// Discards the rest of an over-long line.
fn skipLine(input: *Io.Reader) error{ReadFailed}!void {
    _ = input.discardDelimiterInclusive(line_end) catch |err| switch (err) {
        error.EndOfStream => return,
        error.ReadFailed => return error.ReadFailed,
    };
}

test {
    std.testing.refAllDecls(@This());
}
