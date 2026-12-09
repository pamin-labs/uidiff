//! Lists the repository's source trees and parses their Zig files for the source tests.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Ast = std.zig.Ast;

/// One parsed Zig file, owned until deinit.
pub const Source = struct {
    /// Repository-relative path with forward slashes.
    path: []const u8,
    text: [:0]const u8,
    tree: Ast,

    /// Releases the path, text and syntax tree.
    pub fn deinit(self: *Source, allocator: Allocator) void {
        self.tree.deinit(allocator);
        allocator.free(self.text);
        allocator.free(self.path);
        self.* = undefined;
    }
};

/// A builtin call: its node, its name with the `@`, and its arguments.
pub const BuiltinCall = struct {
    node: Ast.Node.Index,
    name: []const u8,
    params: []const Ast.Node.Index,
};

/// Walks a tree's nodes in index order.
pub const Nodes = struct {
    tree: *const Ast,
    index: usize = 0,

    /// Returns the next node, or null past the last.
    pub fn next(self: *Nodes) ?Ast.Node.Index {
        if (self.index == self.tree.nodes.len) return null;
        defer self.index += 1;
        return @fromBackingInt(@intCast(self.index));
    }
};

/// Walks a tree's builtin calls in node order. A call's params point into
/// the walker and stay valid until the next call to next.
pub const BuiltinCalls = struct {
    nodes: Nodes,
    buffer: [2]Ast.Node.Index = undefined,

    /// Returns the next builtin call, or null past the last node.
    pub fn next(self: *BuiltinCalls) ?BuiltinCall {
        while (self.nodes.next()) |node| {
            if (builtinCall(self.nodes.tree, &self.buffer, node)) |call| return call;
        }
        return null;
    }
};

/// Failures listing the source trees.
pub const ListError = Io.Dir.OpenError || Io.Dir.SelectiveWalker.Error || Allocator.Error || error{SourceSymlink};

/// Failures reading or parsing a source file.
pub const ParseError = Io.Dir.ReadFileAllocError || Allocator.Error || error{SyntaxError};

/// Parses each Zig file under the roots in turn, or only those under one
/// directory. Each source stays valid until the next call to next.
pub const ZigSources = struct {
    io: Io,
    allocator: Allocator,
    paths: []const []const u8,
    /// A directory as inDirectory takes it, or null for every root.
    directory: ?[]const u8,
    index: usize = 0,
    current: ?Source = null,

    /// Lists the files to parse.
    pub fn init(io: Io, allocator: Allocator, directory: ?[]const u8) ListError!ZigSources {
        return .{ .io = io, .allocator = allocator, .paths = try listFiles(io, allocator), .directory = directory };
    }

    /// Releases the list and the last source.
    pub fn deinit(self: *ZigSources) void {
        self.release();
        freeFiles(self.allocator, self.paths);
        self.* = undefined;
    }

    /// Releases the previous source and parses the next Zig file, or
    /// returns null past the last.
    pub fn next(self: *ZigSources) ParseError!?*const Source {
        self.release();
        while (self.index < self.paths.len) {
            const path = self.paths[self.index];
            self.index += 1;
            if (!isZig(path)) continue;
            if (self.directory) |directory| if (!inDirectory(path, directory)) continue;
            self.current = parse(self.io, self.allocator, path) catch |err| {
                std.debug.print("{s}: {t}\n", .{ path, err });
                return err;
            };
            return &self.current.?;
        }
        return null;
    }

    fn release(self: *ZigSources) void {
        if (self.current) |*source| source.deinit(self.allocator);
        self.current = null;
    }
};

/// The directories every source test covers.
const roots = [_][]const u8{ "src", "build", "bench", "tools", "tests", "npm", "scripts", "skills", ".github" };

/// The path a source test's in-test case is parsed under, where the check
/// does not read it.
pub const case_path = "case.zig";

/// The suffix that names a Zig source file.
pub const zig_suffix = ".zig";

/// The builtin that imports a file or module.
const import_name = "@import";

/// The largest file a source test reads.
pub const max_file_bytes = 1024 * 1024;

/// Lists every file under the roots as repository-relative paths with
/// forward slashes. The caller frees each path and the list.
pub fn listFiles(io: Io, allocator: Allocator) ListError![][]const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (paths.items) |path| allocator.free(path);
        paths.deinit(allocator);
    }
    for (roots) |root| {
        var dir = try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(allocator);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind == .sym_link) return error.SourceSymlink;
            if (entry.kind != .file) continue;
            const path = try std.mem.concat(allocator, u8, &.{ root, "/", entry.path });
            std.mem.replaceScalar(u8, path, '\\', '/');
            errdefer allocator.free(path);
            try paths.append(allocator, path);
        }
    }
    return paths.toOwnedSlice(allocator);
}

/// Frees a list from listFiles.
pub fn freeFiles(allocator: Allocator, paths: []const []const u8) void {
    for (paths) |path| allocator.free(path);
    allocator.free(paths);
}

/// Reads and parses one Zig file. Fails on a syntax error.
pub fn parse(io: Io, allocator: Allocator, path: []const u8) ParseError!Source {
    const text = try Io.Dir.cwd().readFileAllocOptions(io, path, allocator, .limited(max_file_bytes), .of(u8), 0);
    errdefer allocator.free(text);
    return fromText(allocator, path, text);
}

/// Parses a copy of text, such as a test case's literal. Fails on a syntax
/// error.
pub fn fromLiteral(allocator: Allocator, path: []const u8, text: []const u8) ParseError!Source {
    const copy = try allocator.dupeSentinel(u8, text, 0);
    errdefer allocator.free(copy);
    return fromText(allocator, path, copy);
}

/// Reports whether a path names a Zig file.
pub fn isZig(path: []const u8) bool {
    return std.mem.endsWith(u8, path, zig_suffix);
}

/// Reports whether a node is an @import call, whatever its arguments.
pub fn isImport(tree: *const Ast, node: Ast.Node.Index) bool {
    var buffer: [2]Ast.Node.Index = undefined;
    const call = builtinCall(tree, &buffer, node) orelse return false;
    return std.mem.eql(u8, call.name, import_name);
}

/// Returns the string-literal token, as written, of an @import call with
/// exactly one string-literal argument, or null for any other node.
pub fn importLiteral(tree: *const Ast, node: Ast.Node.Index) ?[]const u8 {
    var buffer: [2]Ast.Node.Index = undefined;
    const call = builtinCall(tree, &buffer, node) orelse return null;
    if (!std.mem.eql(u8, call.name, import_name)) return null;
    if (call.params.len != 1 or tree.nodeTag(call.params[0]) != .string_literal) return null;
    return tree.tokenSlice(tree.nodeMainToken(call.params[0]));
}

/// Tests whether a normalized source path belongs to a named directory.
pub fn inDirectory(path: []const u8, directory: []const u8) bool {
    return std.mem.endsWith(u8, directory, "/") and std.mem.startsWith(u8, path, directory);
}

/// Returns node as a builtin call, or null for any other node. The call's
/// params may point into buffer.
fn builtinCall(tree: *const Ast, buffer: *[2]Ast.Node.Index, node: Ast.Node.Index) ?BuiltinCall {
    const params = tree.builtinCallParams(buffer, node) orelse return null;
    return .{ .node = node, .name = tree.tokenSlice(tree.nodeMainToken(node)), .params = params };
}

/// Parses text the caller allocated; the source then owns it. On an error
/// the caller still owns the text.
fn fromText(allocator: Allocator, path: []const u8, text: [:0]const u8) ParseError!Source {
    var tree = try Ast.parse(allocator, text, .{});
    errdefer tree.deinit(allocator);
    if (tree.errors.len != 0) return error.SyntaxError;
    return .{ .path = try allocator.dupe(u8, path), .text = text, .tree = tree };
}

test {
    std.testing.refAllDecls(@This());
}
