//! Checks that each figure README.md and the uidiff skill restate equals the
//! integer literal of the source constant that owns it.
const std = @import("std");
const files = @import("files.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

/// A source constant and the documents that restate it as a figure.
const Figure = struct {
    source: []const u8,
    constant: []const u8,
    /// The text right after the figure's digits, wherever a document states
    /// it, with each whitespace run written as one space.
    unit: []const u8,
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
const move_unit = " CSS px";
const region_unit = " pixels are treated as noise";

const figures = [_]Figure{
    .{ .source = moves, .constant = "min_move_height", .unit = move_unit, .documents = &.{ readme, skill } },
    .{ .source = collector, .constant = "min_region_pixels", .unit = region_unit, .documents = &.{ readme, skill } },
    .{ .source = scale, .constant = "max_significant_digits", .unit = " digits after leading zeros", .documents = &.{readme} },
    .{ .source = scale, .constant = "max_fraction_digits", .unit = " decimal places after trailing zeros", .documents = &.{readme} },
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
/// occurrence of unit follows a whole number that equals expected, so a unit
/// wrapped across lines counts and the end of another number ("1.4") does not.
fn checkText(allocator: Allocator, text: []const u8, unit: []const u8, expected: u64) (FigureError || Allocator.Error)!void {
    const collapsed = try collapseWhitespace(allocator, text);
    defer allocator.free(collapsed);
    var stated = false;
    var start: usize = 0;
    while (std.mem.findPos(u8, collapsed, start, unit)) |end| : (start = end + unit.len) {
        var first = end;
        while (first > 0 and std.ascii.isDigit(collapsed[first - 1])) first -= 1;
        if (first > 0 and collapsed[first - 1] != ' ') return error.FigureDiffers;
        const figure = std.fmt.parseInt(u64, collapsed[first..end], 10) catch return error.FigureDiffers;
        if (figure != expected) return error.FigureDiffers;
        stated = true;
    }
    if (!stated) return error.FigureMissing;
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
            checkText(allocator, text, figure.unit, expected) catch |err| {
                std.debug.print("{s}: \"{s}\" is not stated as {s}'s {s} = {d}: {t}\n", .{ document, figure.unit, figure.source, figure.constant, expected, err });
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
}
