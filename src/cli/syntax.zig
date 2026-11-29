//! The command's syntax: process arguments and JSON request lines, each
//! parsed into requests, and the usage text.
const std = @import("std");
const args = @import("syntax/args.zig");
const request = @import("syntax/request.zig");

/// The files and options of one comparison.
pub const Request = request.Request;
/// Why a request line names no request.
pub const ParseError = request.ParseError;
/// Parses a request line into a request whose strings live in an arena.
pub const parseLine = request.parseLine;
/// The offending argument and why it could not be used.
pub const Issue = args.Issue;
/// Parses process arguments into a command or the first usage issue.
pub const parse = args.parse;
/// What a bare command is told when standard input is a terminal.
pub const no_paths = args.no_paths;
/// Usage text for help and malformed arguments.
pub const usage = args.usage;

/// Parses arguments or a request line the fuzzer builds. The fuzzer runs one
/// fuzz test per test binary, so both parsers share the CLI's one target.
pub fn fuzz(_: void, smith: *std.testing.Smith) !void {
    if (smith.value(bool)) return args.fuzzParse({}, smith);
    return request.fuzzParseLine({}, smith);
}

test {
    std.testing.refAllDecls(args);
    std.testing.refAllDecls(request);
    std.testing.refAllDecls(@This());
}
