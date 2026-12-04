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
    var calls: files.BuiltinCalls = .{ .nodes = .{ .tree = tree } };
    while (calls.next()) |call| {
        if (!std.mem.eql(u8, call.name, "@setRuntimeSafety")) continue;
        if (call.params.len != 1 or !std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(call.params[0])), "true"))
            return error.RuntimeSafetyOptOut;
    }
}

fn checkText(text: [:0]const u8) !void {
    var source = try files.fromLiteral(testing.allocator, files.case_path, text);
    defer source.deinit(testing.allocator);
    try checkTree(&source.tree);
}

test "no file in src/ opts out of runtime safety" {
    const io = testing.io;
    const allocator = testing.allocator;
    var sources: files.ZigSources = try .init(io, allocator, checked_root);
    defer sources.deinit();
    while (try sources.next()) |source| {
        checkTree(&source.tree) catch |err| {
            std.debug.print("{s}: {t}\n", .{ source.path, err });
            return err;
        };
    }
}

test "the safety check rejects literal and computed opt-outs" {
    try testing.expectError(error.RuntimeSafetyOptOut, checkText("fn f() void { @setRuntimeSafety(false); }"));
    try testing.expectError(error.RuntimeSafetyOptOut, checkText("const enabled = false; fn f() void { @setRuntimeSafety(enabled); }"));
    try checkText("fn f() void { @setRuntimeSafety(true); } // @setRuntimeSafety(false)");
    try testing.expectError(error.SyntaxError, checkText("fn f() void { @setRuntimeSafety(false) }"));
}

test {
    std.testing.refAllDecls(@This());
}
