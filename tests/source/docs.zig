//! Checks that each figure README.md and the uidiff skill restate equals the
//! integer literal of the source constant that owns it.
const std = @import("std");
const files = @import("files.zig");
const testing = std.testing;
const Ast = std.zig.Ast;

/// A figure a document restates and the constant that owns it.
const Figure = struct {
    document: []const u8,
    /// The text right after the figure's digits, wherever the document
    /// states it.
    unit: []const u8,
    source: []const u8,
    constant: []const u8,
};

/// A document that never states its figure or states another number, or a
/// constant that is missing or not an integer literal.
const FigureError = error{ FigureMissing, FigureDiffers, ConstantMissing, ConstantNotLiteral };

const readme = "README.md";
const skill = "skills/uidiff/SKILL.md";
const moves = "src/diff/regions/moves.zig";
const collector = "src/diff/regions/collector.zig";
const scale = "src/value/scale.zig";
const move_unit = " CSS px";
const region_unit = " pixels are treated as noise";

const figures = [_]Figure{
    .{ .document = readme, .unit = move_unit, .source = moves, .constant = "min_move_height" },
    .{ .document = skill, .unit = move_unit, .source = moves, .constant = "min_move_height" },
    .{ .document = readme, .unit = region_unit, .source = collector, .constant = "min_region_pixels" },
    .{ .document = skill, .unit = region_unit, .source = collector, .constant = "min_region_pixels" },
    .{ .document = readme, .unit = " digits after leading zeros", .source = scale, .constant = "max_significant_digits" },
    .{ .document = readme, .unit = " decimal places after trailing zeros", .source = scale, .constant = "max_fraction_digits" },
};

/// Largest document read.
const max_document_bytes = 1024 * 1024;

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

/// Checks that the text states the figure at least once and that the digits
/// before every occurrence of unit spell expected.
fn checkText(text: []const u8, unit: []const u8, expected: u64) FigureError!void {
    var stated = false;
    var start: usize = 0;
    while (std.mem.findPos(u8, text, start, unit)) |end| : (start = end + unit.len) {
        var first = end;
        while (first > 0 and std.ascii.isDigit(text[first - 1])) first -= 1;
        const figure = std.fmt.parseInt(u64, text[first..end], 10) catch return error.FigureDiffers;
        if (figure != expected) return error.FigureDiffers;
        stated = true;
    }
    if (!stated) return error.FigureMissing;
}

test "every figure a document restates equals its constant" {
    const io = testing.io;
    const allocator = testing.allocator;
    for (figures) |figure| {
        var source = try files.parse(io, allocator, figure.source);
        defer source.deinit(allocator);
        const expected = try constantValue(&source.tree, figure.constant);
        const text = try std.Io.Dir.cwd().readFileAlloc(io, figure.document, allocator, .limited(max_document_bytes));
        defer allocator.free(text);
        checkText(text, figure.unit, expected) catch |err| {
            std.debug.print("{s}: \"{s}\" is not stated as {s}'s {s} = {d}: {t}\n", .{ figure.document, figure.unit, figure.source, figure.constant, expected, err });
            return err;
        };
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
    try checkText("shorter than\n4 CSS px, at least 4 CSS px", move_unit, 4);
    try testing.expectError(error.FigureDiffers, checkText("at least 4 CSS px, then 5 CSS px", move_unit, 4));
    try testing.expectError(error.FigureDiffers, checkText("smaller than four pixels are treated as noise", region_unit, 4));
    try testing.expectError(error.FigureMissing, checkText("no figure here", move_unit, 4));
}
