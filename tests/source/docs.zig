//! Checks that each figure README.md and the uidiff skill restate equals the
//! integer literal of the source constant that owns it.
const std = @import("std");
const files = @import("files.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

/// The text beside a figure's digits, wherever a document states it, with
/// each whitespace run written as one space.
const Anchor = union(enum) {
    /// The text right before the digits, or before one space and the digits.
    prefix: []const u8,
    /// The text right after the digits.
    unit: []const u8,

    fn phrase(anchor: Anchor) []const u8 {
        return switch (anchor) {
            inline else => |written| written,
        };
    }
};

/// A source constant and the documents that restate it as a figure.
const Figure = struct {
    source: []const u8,
    constant: []const u8,
    anchor: Anchor,
    documents: []const []const u8,
};

/// A document that never states its figure or states another number, or a
/// constant that is missing or not an integer literal.
const FigureError = error{ FigureMissing, FigureDiffers, ConstantMissing, ConstantNotLiteral };

// The same name as package.py's README, which Zig cannot import.
const readme = "README.md";
const skill = "skills/uidiff/SKILL.md";
const moves = "src/diff/regions/moves.zig";
const collector = "src/diff/regions/collector.zig";
const scale = "src/value/scale.zig";
const report = "src/report.zig";
const annotate_geometry = "src/annotate/geometry.zig";
const move_unit: Anchor = .{ .unit = " CSS px" };
const region_unit: Anchor = .{ .unit = " pixels are treated as noise" };
const json_version: Anchor = .{ .prefix = "\"version\":" };
const prose_version: Anchor = .{ .prefix = "(version" };

const figures = [_]Figure{
    .{ .source = moves, .constant = "min_move_height", .anchor = move_unit, .documents = &.{ readme, skill } },
    .{ .source = collector, .constant = "min_region_pixels", .anchor = region_unit, .documents = &.{ readme, skill } },
    .{ .source = scale, .constant = "max_significant_digits", .anchor = .{ .unit = " digits after leading zeros" }, .documents = &.{readme} },
    .{ .source = scale, .constant = "max_fraction_digits", .anchor = .{ .unit = " decimal places after trailing zeros" }, .documents = &.{readme} },
    .{ .source = report, .constant = "version", .anchor = json_version, .documents = &.{ readme, skill } },
    .{ .source = report, .constant = "version", .anchor = prose_version, .documents = &.{skill} },
    .{ .source = annotate_geometry, .constant = "panoramic_aspect", .anchor = .{ .unit = " times as wide as it is tall" }, .documents = &.{ readme, skill } },
};

/// Returns the integer a top-level constant is initialized with, directly
/// or as the one argument of a call such as `CssPx.init(4)`.
fn constantValue(tree: *const Ast, name: []const u8) FigureError!u64 {
    for (tree.rootDecls()) |node| {
        const decl = tree.fullVarDecl(node) orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(decl.ast.mut_token + 1), name)) continue;
        var literal = decl.ast.init_node.unwrap() orelse return error.ConstantNotLiteral;
        var buffer: [1]Ast.Node.Index = undefined;
        if (tree.fullCall(&buffer, literal)) |call| {
            if (call.ast.params.len != 1) return error.ConstantNotLiteral;
            literal = call.ast.params[0];
        }
        if (tree.nodeTag(literal) != .number_literal) return error.ConstantNotLiteral;
        return std.fmt.parseInt(u64, tree.tokenSlice(tree.nodeMainToken(literal)), 0) catch error.ConstantNotLiteral;
    }
    return error.ConstantMissing;
}

/// Checks that the text states the figure at least once and that every
/// occurrence of the anchor's phrase is beside a whole number that equals
/// expected, so a phrase wrapped across lines counts and part of another
/// number ("1.4") does not. A prefix that begins other words is skipped.
fn checkText(allocator: Allocator, text: []const u8, anchor: Anchor, expected: u64) (FigureError || Allocator.Error)!void {
    const collapsed = try collapseWhitespace(allocator, text);
    defer allocator.free(collapsed);
    const phrase = anchor.phrase();
    var stated = false;
    var start: usize = 0;
    while (std.mem.findPos(u8, collapsed, start, phrase)) |at| : (start = at + phrase.len) {
        const digits = switch (anchor) {
            .prefix => if (beginsWord(collapsed, at + phrase.len)) continue else numberAfter(collapsed, at + phrase.len),
            .unit => numberBefore(collapsed, at),
        } orelse return error.FigureDiffers;
        const figure = std.fmt.parseInt(u64, digits, 10) catch return error.FigureDiffers;
        if (figure != expected) return error.FigureDiffers;
        stated = true;
    }
    if (!stated) return error.FigureMissing;
}

/// Returns the digits that end at end, or null when a character other than
/// a space comes right before them.
fn numberBefore(text: []const u8, end: usize) ?[]const u8 {
    var first = end;
    while (first > 0 and std.ascii.isDigit(text[first - 1])) first -= 1;
    if (first > 0 and text[first - 1] != ' ') return null;
    return text[first..end];
}

/// Whether a letter comes at begin, or after one space there, so a prefix
/// ends there inside other words ("(versioned", "(version history)").
fn beginsWord(text: []const u8, begin: usize) bool {
    const first = afterSpace(text, begin);
    return first < text.len and std.ascii.isAlphabetic(text[first]);
}

/// Returns the digits, possibly none, that start at begin, or after one space
/// there, or null when a letter or a decimal fraction comes right after them.
fn numberAfter(text: []const u8, begin: usize) ?[]const u8 {
    const first = afterSpace(text, begin);
    var end = first;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    if (end < text.len and std.ascii.isAlphabetic(text[end])) return null;
    if (end + 1 < text.len and text[end] == '.' and std.ascii.isDigit(text[end + 1])) return null;
    return text[first..end];
}

/// Returns the index after the one space at begin, or begin when none is there.
fn afterSpace(text: []const u8, begin: usize) usize {
    return if (begin < text.len and text[begin] == ' ') begin + 1 else begin;
}

/// Returns a copy of text with each whitespace run replaced by one space.
/// The caller frees it.
fn collapseWhitespace(allocator: Allocator, text: []const u8) Allocator.Error![]u8 {
    var collapsed: std.ArrayList(u8) = try .initCapacity(allocator, text.len);
    errdefer collapsed.deinit(allocator);
    var words = std.mem.tokenizeAny(u8, text, &std.ascii.whitespace);
    while (words.next()) |word| {
        if (collapsed.items.len > 0) collapsed.appendAssumeCapacity(' ');
        collapsed.appendSliceAssumeCapacity(word);
    }
    return collapsed.toOwnedSlice(allocator);
}

test "every figure a document restates equals its constant" {
    const io = testing.io;
    const allocator = testing.allocator;
    for (figures) |figure| {
        var source = try files.parse(io, allocator, figure.source);
        defer source.deinit(allocator);
        const expected = try constantValue(&source.tree, figure.constant);
        for (figure.documents) |document| {
            const text = try std.Io.Dir.cwd().readFileAlloc(io, document, allocator, .limited(files.max_file_bytes));
            defer allocator.free(text);
            checkText(allocator, text, figure.anchor, expected) catch |err| {
                std.debug.print("{s}: \"{s}\" is not stated as {s}'s {s} = {d}: {t}\n", .{ document, figure.anchor.phrase(), figure.source, figure.constant, expected, err });
                return err;
            };
        }
    }
}

test "the figure check reads literals and rejects a missing or different figure" {
    const allocator = testing.allocator;
    var source = try files.fromLiteral(allocator, files.case_path,
        \\const plain = 15;
        \\const wrapped = value.CssPx.init(4);
        \\const computed = 2 * 2;
    );
    defer source.deinit(allocator);
    try testing.expectEqual(15, try constantValue(&source.tree, "plain"));
    try testing.expectEqual(4, try constantValue(&source.tree, "wrapped"));
    try testing.expectError(error.ConstantNotLiteral, constantValue(&source.tree, "computed"));
    try testing.expectError(error.ConstantMissing, constantValue(&source.tree, "absent"));
    try checkText(allocator, "shorter than\n4 CSS px, at least 4 CSS px", move_unit, 4);
    try checkText(allocator, "4 CSS px at the start", move_unit, 4);
    try testing.expectError(error.FigureDiffers, checkText(allocator, "at least 4 CSS px, then 5 CSS px", move_unit, 4));
    try testing.expectError(error.FigureDiffers, checkText(allocator, "at least 4 CSS px, then 5\nCSS px", move_unit, 4));
    try testing.expectError(error.FigureDiffers, checkText(allocator, "a 1.4 CSS px run", move_unit, 4));
    try testing.expectError(error.FigureDiffers, checkText(allocator, "a -4 CSS px run", move_unit, 4));
    try testing.expectError(error.FigureDiffers, checkText(allocator, "smaller than four pixels are treated as noise", region_unit, 4));
    try testing.expectError(error.FigureMissing, checkText(allocator, "no figure here", move_unit, 4));
    try checkText(allocator, "{ \"version\": 2, \"regions\": [] }", json_version, 2);
    try checkText(allocator, "{\"report\":{\"version\":2,\"regions\":[]}}", json_version, 2);
    try checkText(allocator, "The line's `report` (version\n2) carries", prose_version, 2);
    try testing.expectError(error.FigureDiffers, checkText(allocator, "\"version\": 2, then \"version\": 3", json_version, 2));
    try testing.expectError(error.FigureDiffers, checkText(allocator, "\"version\": 20", json_version, 2));
    try testing.expectError(error.FigureDiffers, checkText(allocator, "\"version\": 2.1", json_version, 2));
    try testing.expectError(error.FigureDiffers, checkText(allocator, "\"version\": \"2\"", json_version, 2));
    try testing.expectError(error.FigureDiffers, checkText(allocator, "(version 2a)", prose_version, 2));
    try checkText(allocator, "(versioned JSON) and (version 2)", prose_version, 2);
    try testing.expectError(error.FigureMissing, checkText(allocator, "(version history)", prose_version, 2));
    try testing.expectError(error.FigureMissing, checkText(allocator, "Version 2 added `revealed`; version 1 reported it", prose_version, 2));
}
