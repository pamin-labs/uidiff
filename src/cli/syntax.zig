//! The command's syntax: process arguments and JSON request lines, each
//! parsed into requests, and the usage text.
const std = @import("std");
const args = @import("syntax/args.zig");
const request = @import("syntax/request.zig");

/// One comparison's paths and options, borrowing the arguments or the line's arena.
pub const Request = request.Request;
/// Why a request line was refused: bad JSON or fields, a bad scale, or no memory.
pub const ParseError = request.ParseError;
/// Parses one JSON request line into a Request whose strings live in the arena.
pub const parseLine = request.parseLine;
/// A usage error: the argument at fault, empty when none, and its reason for the message.
pub const Issue = args.Issue;
/// Parses process arguments, checking every one before running any comparison.
pub const parse = args.parse;
/// The issue a bare command reports when standard input is a terminal, not request lines.
pub const no_paths = args.no_paths;
/// The text of usage.txt, printed for --help on stdout and after a usage error on stderr.
pub const usage = args.usage;

/// Parses arguments or a request line the fuzzer builds. The fuzzer runs one
/// fuzz test per test binary, so both parsers share the CLI's one target.
/// std.testing.fuzz requires a callback returning anyerror!void.
pub fn fuzz(_: void, smith: *std.testing.Smith) anyerror!void {
    if (smith.value(bool)) return args.fuzzParse({}, smith);
    return request.fuzzParseLine({}, smith);
}

test {
    std.testing.refAllDecls(args);
    std.testing.refAllDecls(request);
    std.testing.refAllDecls(@This());
}
