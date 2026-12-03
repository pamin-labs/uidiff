//! One comparison the command asks for, and the JSON request line that
//! names one on standard input.
const std = @import("std");
const uidiff = @import("uidiff");
const Allocator = std.mem.Allocator;

/// The files and options of one comparison. Slices borrow the arguments or
/// the arena a request line was parsed into.
pub const Request = struct {
    paths: uidiff.Paths,
    options: uidiff.FileCompareOptions = .{},
};

/// A request line field that must be a JSON string. std.json would also
/// read a byte slice from an array of numbers, which no request field
/// holds. Its bytes are a copy in the parse arena only because
/// `line_options.allocate` is `.alloc_always`; under `.alloc_if_needed`
/// they could borrow the line.
const RequestString = struct {
    bytes: []const u8,

    /// Reads one string token and refuses any other.
    pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) !RequestString {
        return switch (try source.nextAllocMax(allocator, options.allocate.?, options.max_value_len.?)) {
            // Under line_options only `.allocated_string` arrives; `.string`
            // is kept so the arm stays correct under other options.
            inline .string, .allocated_string => |bytes| .{ .bytes = bytes },
            else => error.UnexpectedToken,
        };
    }
};

/// One input line's fields.
const Line = struct {
    before: RequestString,
    after: RequestString,
    /// The `--scale` grammar; the command line's default when absent.
    scale: ?RequestString = null,
    /// Where to write the annotated sheet, if wanted.
    annotate: ?RequestString = null,
};

/// Why a line names no request.
pub const ParseError = error{ InvalidInput, InvalidScale, OutOfMemory };

const max_fuzz_line_bytes = 64;

/// Copies strings into the arena, so the line's bytes may be reused; skips
/// unknown fields and refuses a repeated one.
const line_options: std.json.ParseOptions = .{
    .ignore_unknown_fields = true,
    .duplicate_field_behavior = .@"error",
    .allocate = .alloc_always,
};

/// Parses a request line. Its strings live in arena, so the caller may
/// reuse line's bytes once it returns.
pub fn parseLine(arena: Allocator, line: []const u8) ParseError!Request {
    const fields = std.json.parseFromSliceLeaky(Line, arena, line, line_options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidInput,
    };
    var request: Request = .{ .paths = .{
        .before = fields.before.bytes,
        .after = fields.after.bytes,
        .sheet = if (fields.annotate) |sheet| sheet.bytes else null,
    } };
    if (fields.scale) |text| request.options.compare.scale = uidiff.Scale.parse(text.bytes) orelse return error.InvalidScale;
    return request;
}

/// Parses a request line the fuzzer builds; the CLI's one fuzz target calls it.
pub fn fuzzParseLine(_: void, smith: *std.testing.Smith) error{TestUnexpectedResult}!void {
    var storage: [max_fuzz_line_bytes]u8 = undefined;
    const line = storage[0..smith.slice(&storage)];
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const request = parseLine(arena.allocator(), line) catch return;
    try std.testing.expect(request.options.compare.scale.isValid());
}

test "a request line names the files and scale of one comparison" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const full = try parseLine(arena.allocator(),
        \\{"before":"a.png","after":"b\u002epng","scale":"1.5","annotate":"sheet.png","note":[1]}
    );
    try std.testing.expectEqualStrings("a.png", full.paths.before);
    try std.testing.expectEqualStrings("b.png", full.paths.after);
    try std.testing.expectEqualStrings("sheet.png", full.paths.sheet.?);
    try std.testing.expectEqual(@as(f64, 1.5), full.options.compare.scale.factor);
    const plain_line = try std.json.Stringify.valueAlloc(arena.allocator(), .{ .before = "a", .after = "b", .annotate = @as(?[]const u8, null) }, .{});
    const plain = try parseLine(arena.allocator(), try std.mem.concat(arena.allocator(), u8, &.{ plain_line, "\r" }));
    const defaults: Request = .{ .paths = .{ .before = "a", .after = "b" } };
    try std.testing.expectEqual(defaults.options.compare.scale.factor, plain.options.compare.scale.factor);
    try std.testing.expectEqual(@as(?[]const u8, null), plain.paths.sheet);
    // Unknown fields are skipped whatever they hold, even when repeated,
    // and an escaped name matches its field.
    const extra = try parseLine(arena.allocator(),
        \\{"note":{"a":[1,null]},"note":2,"\u0062efore":"a","after":"b"}
    );
    try std.testing.expectEqualStrings("a", extra.paths.before);
    try std.testing.expectEqualStrings("b", extra.paths.after);
    // The pipeline, not the line, refuses an empty sheet path.
    const empty = try parseLine(arena.allocator(), try std.json.Stringify.valueAlloc(arena.allocator(), .{ .before = "a", .after = "b", .annotate = "" }, .{}));
    try std.testing.expectEqualStrings("", empty.paths.sheet.?);
}

test "malformed lines are refused with a code" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "",
        "a.png\tb.png",
        "{\"before\":\"a\"}",
        "{\"before\":\"a\",\"after\":2}",
        "{\"before\":\"a\",\"after\":null}",
        "{\"before\":\"a\",\"after\":\"b\",\"scale\":null,\"scale\":\"2\"}",
        "{\"before\":\"a\",\"after\":\"b\",\"after\":\"c\"}",
        "{\"before\":\"a\",\"after\":\"b\"} {}",
        "[\"a\",\"b\"]",
        // A path is a JSON string, never an array of byte values.
        "{\"before\":\"a\",\"after\":[98]}",
        "{\"before\":[],\"after\":\"b\"}",
        "{\"before\":\"a\",\"after\":\"b\",\"scale\":[\"2\"]}",
        "{\"before\":\"a\",\"after\":\"b\",\"annotate\":true}",
    }) |line| try std.testing.expectError(error.InvalidInput, parseLine(arena.allocator(), line));
    for ([_][]const u8{ "", "0", "1e2", "2x" }) |scale| {
        const line = try std.json.Stringify.valueAlloc(arena.allocator(), .{ .before = "a", .after = "b", .scale = scale }, .{});
        try std.testing.expectError(error.InvalidScale, parseLine(arena.allocator(), line));
    }
}

test {
    std.testing.refAllDecls(@This());
}
