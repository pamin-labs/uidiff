//! Refuses `@setRuntimeSafety` with anything but `true` in `src/`, so runtime
//! safety stays on throughout uidiff.
const std = @import("std");
const files = @import("files.zig");
const testing = std.testing;
const Ast = std.zig.Ast;

/// A file under the checked root turns runtime safety off or may do so.
const SafetyError = error{RuntimeSafetyOptOut};

/// The directory whose files must keep runtime safety on.
const checked_root = "src/";

fn checkTree(tree: *const Ast) SafetyError!void {
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [2]Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&buffer, node) orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@setRuntimeSafety")) continue;
        if (params.len != 1 or !std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(params[0])), "true"))
            return error.RuntimeSafetyOptOut;
    }
}

fn checkText(text: [:0]const u8) !void {
    var tree = try Ast.parse(testing.allocator, text, .{});
    defer tree.deinit(testing.allocator);
    try checkTree(&tree);
}

test "no file in src/ opts out of runtime safety" {
    const io = testing.io;
    const allocator = testing.allocator;
    const paths = try files.listFiles(io, allocator);
    defer files.freeFiles(allocator, paths);
    for (paths) |path| {
        if (!std.mem.startsWith(u8, path, checked_root) or !files.isZig(path)) continue;
        var source = try files.parse(io, allocator, path);
        defer source.deinit(allocator);
        checkTree(&source.tree) catch |err| {
            std.debug.print("{s}: {t}\n", .{ path, err });
            return err;
        };
    }
}

test "the safety check rejects literal and computed opt-outs" {
    try testing.expectError(error.RuntimeSafetyOptOut, checkText("fn f() void { @setRuntimeSafety(false); }"));
    try testing.expectError(error.RuntimeSafetyOptOut, checkText("const enabled = false; fn f() void { @setRuntimeSafety(enabled); }"));
    try checkText("fn f() void { @setRuntimeSafety(true); } // @setRuntimeSafety(false)");
}

test {
    std.testing.refAllDecls(@This());
}
