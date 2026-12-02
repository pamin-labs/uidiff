//! The command's syntax: process arguments and JSON request lines, each
//! parsed into requests, and the usage text.
const std = @import("std");
const args = @import("syntax/args.zig");
const request = @import("syntax/request.zig");

pub const Request = request.Request;
pub const ParseError = request.ParseError;
pub const parseLine = request.parseLine;
pub const Issue = args.Issue;
pub const parse = args.parse;
pub const no_paths = args.no_paths;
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
