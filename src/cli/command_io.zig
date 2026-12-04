//! The command's Io: std.Io.Threaded's thread pool, files and futexes for the
//! operations the command performs, and a trap for every other operation, so
//! this vtable names no implementation of them (process spawning, sockets,
//! links, owners, permissions, timestamps, locks, memory maps and the rest;
//! a Debug build also names Threaded's processExecutablePath, for its traces).
//! Atomic file creation and the standard error lock are written here, through
//! this Io, because Threaded's versions call `Threaded.io`, whose vtable names
//! every implementation.
const std = @import("std");
const builtin = @import("builtin");
const cli_options = @import("cli_options");
const Io = std.Io;
const Threaded = Io.Threaded;
/// The Zig release whose std.Io.Threaded this file's copies were compared
/// with: build.zig.zon's minimum_zig_version. Its patch releases pass the
/// check below, since they fix bugs within one minor release's std interface
/// and the minimum accepts them; a fix to a copied function there is caught
/// only by comparing again by hand.
const compared_zig = cli_options.minimum_zig_version;
const Operation = std.meta.FieldEnum(Io.VTable);

comptime {
    if (builtin.zig_version.major != compared_zig.major or builtin.zig_version.minor != compared_zig.minor)
        @compileError(std.fmt.comptimePrint("Zig {s}: compare src/cli/command_io.zig with this std.Io.Threaded, then raise minimum_zig_version in build.zig.zon", .{builtin.zig_version_string}));
}

/// The process's standard error writer and its lock, which every Io shares.
const Stderr = struct {
    writer: Io.File.Writer = .{
        .io = debug,
        .interface = Io.File.Writer.initInterface(&.{}),
        .file = if (builtin.os.tag == .windows) undefined else .stderr(),
        .mode = .streaming,
    },
    /// Set on the first lock.
    mode: ?Io.Terminal.Mode = null,
    mutex: Io.Mutex = .init,
    /// The thread holding mutex, or `no_thread`; a thread that holds it may
    /// lock again, as a panic while logging does.
    holder: std.Thread.Id = no_thread,
    depth: usize = 0,

    /// The id Threaded uses for no thread.
    const no_thread: std.Thread.Id = std.math.maxInt(std.Thread.Id);
};

/// The operations the command performs, each run by Threaded.
const threaded_operations = [_]Operation{
    .crashHandler,
    .async,
    .concurrent,
    .await,
    .recancel,
    .swapCancelProtection,
    .futexWaitUncancelable,
    .futexWake,
    .operate,
    .dirStatFile,
    .dirCreateFile,
    .dirOpenFile,
    .dirOpenDir,
    .dirClose,
    .dirDeleteFile,
    .dirRename,
    .fileStat,
    .fileLength,
    .fileClose,
    .fileWritePositional,
    .fileReadPositional,
    .fileSeekBy,
    .fileSeekTo,
    .fileIsTty,
    .fileEnableAnsiEscapeCodes,
    .random,
};

/// What a trapped operation's panic says before the operation's name.
const trap_prefix = "uidiff called an Io operation it does not implement: ";

const longest_operation_name = longest: {
    var len = 0;
    for (std.enums.values(Operation)) |operation| len = @max(len, @tagName(operation).len);
    break :longest len;
};

const vtable: Io.VTable = table: {
    var table: Io.VTable = undefined;
    for (std.enums.values(Operation)) |operation| @field(table, @tagName(operation)) = trapOf(operation);
    // Comptime only: the binary keeps the implementations named here.
    const threaded = Threaded.io(undefined).vtable;
    for (threaded_operations) |operation| @field(table, @tagName(operation)) = @field(threaded, @tagName(operation));
    // A Debug build's segfault handler and unexpected-errno traces
    // (std.posix.unexpectedErrno under std.options.unexpected_error_tracing)
    // read the executable's path for its debug info (std.debug.SelfInfo on
    // ELF). Panics print no trace (cli.zig's simple_panic), and release builds
    // are stripped, so they never read it and it traps there.
    if (builtin.mode == .debug) table.processExecutablePath = threaded.processExecutablePath;
    table.dirCreateFileAtomic = createFileAtomic;
    table.lockStderr = lockStderr;
    table.tryLockStderr = tryLockStderr;
    table.unlockStderr = unlockStderr;
    break :table table;
};

/// What std.debug prints panics and logs through: Threaded's process-wide
/// instance, as std's default is.
pub const debug: Io = .{ .userdata = Threaded.global_single_threaded, .vtable = &vtable };

/// Process-wide, as standard error is: `debug` is comptime-known, so its
/// vtable cannot reach state held by main.
var stderr: Stderr = .{};

/// The command's Io over threaded.
pub fn io(threaded: *Threaded) Io {
    return .{ .userdata = threaded, .vtable = &vtable };
}

/// A stub for `operation` that panics, naming it, and ignores its arguments.
fn trapOf(comptime operation: Operation) @FieldType(Io.VTable, @tagName(operation)) {
    const info = @typeInfo(@typeInfo(@FieldType(Io.VTable, @tagName(operation))).pointer.child).@"fn";
    const R = info.return_type.?;
    const P = info.param_types;
    return switch (P.len) {
        1 => &struct {
            fn f(_: P[0].?) R {
                unimplemented(operation);
            }
        }.f,
        2 => &struct {
            fn f(_: P[0].?, _: P[1].?) R {
                unimplemented(operation);
            }
        }.f,
        3 => &struct {
            fn f(_: P[0].?, _: P[1].?, _: P[2].?) R {
                unimplemented(operation);
            }
        }.f,
        4 => &struct {
            fn f(_: P[0].?, _: P[1].?, _: P[2].?, _: P[3].?) R {
                unimplemented(operation);
            }
        }.f,
        5 => &struct {
            fn f(_: P[0].?, _: P[1].?, _: P[2].?, _: P[3].?, _: P[4].?) R {
                unimplemented(operation);
            }
        }.f,
        6 => &struct {
            fn f(_: P[0].?, _: P[1].?, _: P[2].?, _: P[3].?, _: P[4].?, _: P[5].?) R {
                unimplemented(operation);
            }
        }.f,
        else => @compileError("add a trap for this many parameters"),
    };
}

/// Shared by every stub, so each adds only a call.
fn unimplemented(operation: Operation) noreturn {
    @branchHint(.cold);
    const name = @tagName(operation);
    var message: [trap_prefix.len + longest_operation_name]u8 = undefined;
    @memcpy(message[0..trap_prefix.len], trap_prefix);
    @memcpy(message[trap_prefix.len..][0..name.len], name);
    @panic(message[0 .. trap_prefix.len + name.len]);
}

/// A copy of `Threaded.dirCreateFileAtomic` and `Threaded.atomicFileInit`
/// from the Zig release `compared_zig` names, for the one form the command
/// asks for: replacing the destination, in a directory that exists.
fn createFileAtomic(userdata: ?*anyopaque, dir: Io.Dir, dest_path: []const u8, options: Io.Dir.CreateFileAtomicOptions) Io.Dir.CreateFileAtomicError!Io.File.Atomic {
    if (options.make_path or !options.replace) unimplemented(.dirCreateFileAtomic);
    const self = io(@ptrCast(@alignCast(userdata)));
    const dirname = Io.Dir.path.dirname(dest_path);
    const target = if (dirname) |path| try dir.openDir(self, path, .{}) else dir;
    errdefer if (dirname != null) target.close(self);
    while (true) {
        var random_integer: u64 = undefined;
        self.random(@ptrCast(&random_integer));
        const tmp_sub_path = std.fmt.hex(random_integer);
        const file = target.createFile(self, &tmp_sub_path, .{ .permissions = options.permissions, .exclusive = true }) catch |err| switch (err) {
            error.PathAlreadyExists, error.DeviceBusy, error.FileBusy => continue,
            // No path components, creating rather than opening, no locks and no pipe.
            error.IsDir, error.FileTooBig, error.FileLocksUnsupported, error.PipeBusy => return error.Unexpected,
            else => |e| return e,
        };
        return .{
            .file = file,
            .file_basename_hex = random_integer,
            .dest_sub_path = Io.Dir.path.basename(dest_path),
            .file_open = true,
            .file_exists = true,
            .close_dir_on_deinit = dirname != null,
            .dir = target,
        };
    }
}

/// A copy of `Threaded.lockStderr` from the Zig release `compared_zig`
/// names.
fn lockStderr(userdata: ?*anyopaque, terminal_mode: ?Io.Terminal.Mode) Io.Cancelable!Io.LockedStderr {
    const thread = std.Thread.getCurrentId();
    if (@atomicLoad(std.Thread.Id, &stderr.holder, .unordered) != thread) {
        stderr.mutex.lockUncancelable(debug);
        std.debug.assert(stderr.depth == 0);
        @atomicStore(std.Thread.Id, &stderr.holder, thread, .unordered);
    }
    stderr.depth += 1;
    return lockedStderr(userdata, terminal_mode);
}

/// A copy of `Threaded.tryLockStderr` from the Zig release `compared_zig`
/// names.
fn tryLockStderr(userdata: ?*anyopaque, terminal_mode: ?Io.Terminal.Mode) Io.Cancelable!?Io.LockedStderr {
    const thread = std.Thread.getCurrentId();
    if (@atomicLoad(std.Thread.Id, &stderr.holder, .unordered) != thread) {
        if (!stderr.mutex.tryLock()) return null;
        std.debug.assert(stderr.depth == 0);
        @atomicStore(std.Thread.Id, &stderr.holder, thread, .unordered);
    }
    stderr.depth += 1;
    return try lockedStderr(userdata, terminal_mode);
}

/// A copy of `Threaded.initLockedStderr` from the Zig release `compared_zig`
/// names: sets the terminal mode on the first lock, to the one asked for or
/// the one detected from the environment userdata's Threaded holds.
fn lockedStderr(userdata: ?*anyopaque, terminal_mode: ?Io.Terminal.Mode) Io.Cancelable!Io.LockedStderr {
    const mode = stderr.mode orelse mode: {
        const environ = @as(*Threaded, @ptrCast(@alignCast(userdata))).environ.process_environ;
        if (builtin.os.tag == .windows) stderr.writer.file = .stderr();
        const first = terminal_mode orelse try Io.Terminal.Mode.detect(debug, stderr.writer.file, environ.containsConstant("NO_COLOR"), environ.containsConstant("CLICOLOR_FORCE"));
        stderr.mode = first;
        break :mode first;
    };
    return .{ .file_writer = &stderr.writer, .terminal_mode = terminal_mode orelse mode };
}

/// A copy of `Threaded.unlockStderr` from the Zig release `compared_zig`
/// names.
fn unlockStderr(userdata: ?*anyopaque) void {
    _ = userdata;
    if (stderr.writer.err == null) stderr.writer.interface.flush() catch {};
    if (stderr.writer.err) |err| {
        if (err == error.Canceled) debug.recancel();
        stderr.writer.err = null;
    }
    stderr.writer.interface.end = 0;
    stderr.writer.interface.buffer = &.{};
    stderr.depth -= 1;
    if (stderr.depth == 0) {
        @atomicStore(std.Thread.Id, &stderr.holder, Stderr.no_thread, .unordered);
        stderr.mutex.unlock(debug);
    }
}

// Raw std.c calls: std has no helper for a test that expects a panic, so a
// forked child takes it while the parent reads its stderr.
test "an operation the command does not implement panics" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // The child calls this operation and the parent looks for its name.
    const trapped: Operation = .now;
    var pipe: [2]std.c.fd_t = undefined;
    try std.testing.expectEqual(0, std.c.pipe(&pipe));
    const child = std.c.fork();
    try std.testing.expect(child >= 0);
    if (child == 0) {
        _ = std.c.dup2(pipe[1], std.posix.STDERR_FILENO);
        const command = io(Threaded.global_single_threaded);
        _ = @field(command.vtable, @tagName(trapped))(command.userdata, .awake);
        std.c._exit(0);
    }
    _ = std.c.close(pipe[1]);
    defer _ = std.c.close(pipe[0]);
    // Read to the end before waiting, so a trace longer than the pipe's
    // buffer cannot block the child; text past the buffer is dropped.
    var message: [4096]u8 = undefined;
    var len: usize = 0;
    var discard: [4096]u8 = undefined;
    while (true) {
        const room = message[len..];
        const target = if (room.len > 0) room else &discard;
        const n = std.c.read(pipe[0], target.ptr, target.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) break;
        if (room.len > 0) len += @intCast(n);
    }
    var status: c_int = undefined;
    try std.testing.expectEqual(child, std.c.waitpid(child, &status, 0));
    try std.testing.expect(std.posix.W.IFSIGNALED(@bitCast(status)));
    try std.testing.expect(std.mem.indexOf(u8, message[0..len], trap_prefix ++ @tagName(trapped)) != null);
}

test {
    std.testing.refAllDecls(@This());
}
