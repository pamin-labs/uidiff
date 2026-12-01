//! Command entry point, argument translation, output and process exit status.
const std = @import("std");
const uidiff = @import("uidiff");
const pages = @import("cli/pages.zig");
const run = @import("cli/run.zig");
const reuse = @import("cli/reuse.zig");
const command_io = @import("cli/command_io.zig");
const syntax = @import("cli/syntax.zig");
const status = @import("cli/status.zig");
const Status = status.Status;
const Exit = status.Exit;
const cli_options = @import("cli_options");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Prints the panic message without linking stack-trace formatting.
pub const panic = std.debug.simple_panic;

/// Panics and logs go through the command's Io rather than std's default,
/// whose vtable names every Threaded operation.
pub const std_options_debug_io = command_io.debug;

const StartError = std.process.Args.ToSliceError || Allocator.Error || Io.Cancelable || Io.File.Writer.Error || Io.File.Reader.Error || run.Error;

/// Empty: main maps every failure to exit status 2 and a log line, because an
/// error returned from main would exit with 1, the status for changed images.
pub const MainError = error{};

/// The CLI uses filesystem I/O only. It gives threads no alternate signal
/// stack in any build mode, so a stack overflow ends the process without
/// the crash message the segfault handler would print from that stack.
pub const std_options: std.Options = .{ .networking = false, .signal_stack_size = null };

/// What the command names when standard output fails.
const stdout_name = "stdout";
/// What the command names when standard input fails.
const stdin_name = "stdin";

const log = std.log.scoped(.uidiff);

/// Runs the requested comparisons and returns the process exit status.
pub fn main(init: std.process.Init.Minimal) MainError!u8 {
    // The decoders' many short-lived blocks go through this allocator. libc
    // is linked for the decoders already, and its malloc reuses freed blocks;
    // tests use std.testing.allocator to check for leaks. Large blocks get
    // mappings of their own instead.
    var mapped: pages.Mapped = .{ .backing = std.heap.c_allocator };
    const allocator = mapped.allocator();
    var threaded: Io.Threaded = .init(allocator, .{ .argv0 = .init(init.args), .environ = init.environ });
    defer threaded.deinit();
    const io = command_io.io(&threaded);
    // Holds the arguments and the request list for the whole run.
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var failed_stream: ?[]const u8 = null;
    const exit = start(io, allocator, arena.allocator(), init.args, &failed_stream) catch |err| exit: {
        if (failed_stream) |name| {
            log.err("{s}: {t}", .{ name, err });
        } else {
            log.err("{t}", .{err});
        }
        break :exit Exit{ .run = .failed };
    };
    return exit.code();
}

/// Runs the command; on a failed stream, failed_stream names it.
fn start(io: Io, allocator: Allocator, arena: Allocator, input: std.process.Args, failed_stream: *?[]const u8) StartError!Exit {
    const argv = try input.toSlice(arena);
    const command = switch (try syntax.parse(arena, argv)) {
        .command => |command| command,
        .issue => |issue| return writeUsageError(io, issue),
    };
    if (command == .stdin and try Io.File.stdin().isTty(io)) return writeUsageError(io, syntax.no_paths);
    var output_buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &output_buffer);
    // Given a buffer only when requests come on standard input.
    var stdin = Io.File.stdin().readerStreaming(io, &.{});
    // Keeps freed large blocks for the next request, holding the process near
    // the memory of the requests in flight; it allocates nothing until a
    // comparison does.
    var blocks: reuse.LargeBlocks = .{ .io = io, .backing = allocator };
    defer blocks.deinit();
    const result = switch (command) {
        .help => writeMessage(&stdout.interface, syntax.usage),
        .version => writeMessage(&stdout.interface, cli_options.version ++ "\n"),
        .compare => |list| run.requests(io, &blocks, list, &stdout.interface),
        .stdin => lines: {
            stdin = Io.File.stdin().readerStreaming(io, try arena.alloc(u8, run.max_line_bytes + 1));
            break :lines run.lines(io, &blocks, &stdin, &stdout.interface);
        },
    };
    const worst = result catch |err| switch (err) {
        error.ReadFailed => {
            failed_stream.* = stdin_name;
            return stdin.err orelse err;
        },
        error.WriteFailed => {
            failed_stream.* = stdout_name;
            return stdout.err orelse err;
        },
    };
    return .{ .run = worst };
}

fn writeMessage(output: *Io.Writer, message: []const u8) Io.Writer.Error!Status {
    try output.writeAll(message);
    try output.flush();
    return .unchanged;
}

/// Writes the issue and the usage text on stderr and returns the exit status.
fn writeUsageError(io: Io, issue: syntax.Issue) Exit {
    @branchHint(.cold);
    var stderr = Io.File.stderr().writerStreaming(io, &.{});
    const separator: []const u8 = if (issue.argument.len == 0) "" else ": ";
    var message = [_][]const u8{ "uidiff: ", issue.message(), separator, issue.argument, "\n", syntax.usage };
    // A failing stderr leaves nowhere to name the failure, so the status alone reports it.
    stderr.interface.writeVecAll(&message) catch return .usage_unwritten;
    return .{ .run = .failed };
}

test "fuzz command arguments and request lines" {
    try std.testing.fuzz({}, syntax.fuzz, .{});
}

test {
    std.testing.refAllDecls(command_io);
    std.testing.refAllDecls(pages);
    std.testing.refAllDecls(run);
    std.testing.refAllDecls(reuse);
    std.testing.refAllDecls(syntax);
    std.testing.refAllDecls(status);
}

test {
    std.testing.refAllDecls(@This());
}
