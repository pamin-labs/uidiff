//! Checks the layout named in AGENTS.md, the import direction between layers
//! and which files may reach named modules, all read from AGENTS.md's tables.
//! The same pass over each file refuses `@setRuntimeSafety` with anything
//! but `true` under `src/`.
const std = @import("std");
const files = @import("files.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Source = files.Source;

/// One row of the layer table: its paths and the layers it may import.
const Layer = struct {
    name: []const u8,
    /// Files, or directories ending in a slash. The first file is the layer's root.
    paths: []const []const u8,
    /// Other layers' names, or named modules.
    imports: []const []const u8,
};

/// One row of the module table: a named module, or `export`, and the files
/// or directories allowed to use it.
const Grant = struct { module: []const u8, importers: []const []const u8 };

/// The facade and private implementation directory of a nested module.
const Submodule = struct { facade: []const u8, directory: []const u8 };

/// One row of the test-only table: a file only test declarations import, and
/// the files or directories whose test declarations may import it.
const TestOnly = struct { path: []const u8, importers: []const []const u8 };

/// One row of the tier table: a unit of a layer and its tier.
/// A unit imports only units of a lower tier.
const Unit = struct { tier: u8, paths: []const []const u8 };

/// The rules AGENTS.md states. Slices borrow its text; free with deinit.
const Rules = struct {
    layers: []Layer,
    grants: []Grant,
    submodules: []Submodule,
    units: []Unit,
    test_only: []TestOnly,
    arena: std.heap.ArenaAllocator,

    fn deinit(self: *Rules) void {
        self.arena.deinit();
        self.* = undefined;
    }

    fn layerOf(self: Rules, path: []const u8) ?*const Layer {
        for (self.layers) |*row| if (covered(row.paths, path)) return row;
        return null;
    }

    fn granted(self: Rules, module: []const u8, path: []const u8) bool {
        for (self.grants) |grant| if (std.mem.eql(u8, grant.module, module)) return covered(grant.importers, path);
        return false;
    }

    fn testOnly(self: Rules, path: []const u8) ?*const TestOnly {
        for (self.test_only) |*row| if (std.mem.eql(u8, row.path, path)) return row;
        return null;
    }

    /// The first test-only file or importer missing on disk, which would
    /// leave the file unguarded under a misspelled name, or null.
    fn missingTestOnlyPath(self: Rules, io: std.Io) ?[]const u8 {
        for (self.test_only) |row| {
            if (!exists(io, row.path)) return row.path;
            for (row.importers) |importer| if (!exists(io, importer)) return importer;
        }
        return null;
    }

    /// The unit holding a path, or null outside the tiered directories: the
    /// layer directories that hold a tier row's path.
    fn unitOf(self: Rules, path: []const u8) !?*const Unit {
        for (self.units) |*unit| if (covered(unit.paths, path)) return unit;
        for (self.layers) |layer| for (layer.paths) |directory| {
            if (files.inDirectory(path, directory) and self.tiered(directory)) return error.UntieredSource;
        };
        return null;
    }

    /// Whether a tier row names a path inside a directory.
    fn tiered(self: Rules, directory: []const u8) bool {
        for (self.units) |unit| for (unit.paths) |named| if (files.inDirectory(named, directory)) return true;
        return false;
    }

    /// Refuses a tier row outside every layer directory, which would tier nothing.
    fn checkTiers(self: Rules) !void {
        for (self.units) |unit| for (unit.paths) |named| {
            if (!self.inLayerDirectory(named)) return error.TierOutsideLayer;
        };
    }

    fn inLayerDirectory(self: Rules, path: []const u8) bool {
        for (self.layers) |layer| for (layer.paths) |directory| if (files.inDirectory(path, directory)) return true;
        return false;
    }
};

const agents_path = "AGENTS.md";
const layout_heading = "## Layout";
const layers_heading = "## Layers";
const max_agents_bytes = 64 * 1024;
/// The module-table row naming files whose exported functions C code calls back.
const export_row = "export";
const testing_root = "src/testing.zig";

const sample_agents =
    \\## Layout
    \\- `src/` and `tests/`
    \\## Layers
    \\| Layer | Paths | May import |
    \\| --- | --- | --- |
    \\| value | `src/value.zig` `src/value/` | |
    \\| diff | `src/diff.zig` `src/diff/` | value |
    \\| codec | `src/codec.zig` `src/codec/` | value |
    \\| annotate | `src/annotate.zig` `src/annotate/` | value |
    \\| testing | `src/testing.zig` `src/testing/` | uidiff |
    \\| api | `src/root.zig` | value, diff, codec, annotate |
    \\| cli | `src/cli.zig` `src/cli/` | `uidiff` |
    \\| test | `tests/` | `uidiff` |
    \\| tool | `bench/` `tools/` | `uidiff` |
    \\
    \\| Module | Importers |
    \\| --- | --- |
    \\| `stb_c` | `src/codec/png/stb.zig` |
    \\| `export` | `src/codec/png/stb.zig` |
    \\| `cases` | `tests/fuzz/` |
    \\| `uidiff_testing` | `tests/decode.zig` |
    \\| `uidiff_test_canvas` | `src/diff/` `src/testing.zig` `src/testing/expect.zig` `src/annotate/` |
    \\
    \\| Submodule root | Implementation directory |
    \\| --- | --- |
    \\| `src/diff/regions.zig` | `src/diff/regions/` |
    \\| `src/diff/regions/rules.zig` | `src/diff/regions/rules/` |
    \\| `src/diff/rows.zig` | `src/diff/rows/` |
    \\| `src/diff/detect.zig` | `src/diff/detect/` |
    \\| `src/diff/span.zig` | `src/diff/span/` |
    \\| `src/annotate/sheet.zig` | `src/annotate/sheet/` |
    \\| `src/annotate/drawing.zig` | `src/annotate/drawing/` |
    \\| `src/codec/png.zig` | `src/codec/png/` |
    \\
    \\| Test-only file | Importers |
    \\| --- | --- |
    \\| `src/codec/png/streams.zig` | `src/codec/png/decoder.zig` |
    \\| `src/testing/jpeg.zig` | `src/codec/jpeg.zig` |
    \\
    \\| Tier | Paths | Holds |
    \\| --- | --- | --- |
    \\| 4 | `src/diff/span.zig` `src/diff/span/` | |
    \\| 2 | `src/diff/rows.zig` `src/diff/rows/` | |
    \\| 2 | `src/diff/regions.zig` `src/diff/regions/` | |
    \\| 1 | `src/diff/cards.zig` | |
    \\| 1 | `src/diff/columns.zig` | |
    \\| 1 | `src/diff/detect.zig` `src/diff/detect/` | |
    \\| 1 | `src/diff/scope.zig` | |
    \\| 0 | `src/diff/mask.zig` | |
    \\| 0 | `src/diff/pixel.zig` | |
    \\| 3 | `src/annotate/sheet.zig` `src/annotate/sheet/` | |
    \\| 2 | `src/annotate/badges.zig` | |
    \\| 2 | `src/annotate/ribbons.zig` | |
    \\| 1 | `src/annotate/drawing.zig` `src/annotate/drawing/` | |
    \\| 0 | `src/annotate/geometry.zig` | |
    \\## Gates
;

/// Returns the backticked paths in a section of AGENTS.md. The caller frees the list.
fn sectionPaths(allocator: Allocator, text: []const u8, heading: []const u8) ![]const []const u8 {
    const items = try ticks(allocator, try section(text, heading));
    errdefer allocator.free(items);
    var kept: usize = 0;
    for (items) |item| if (std.mem.indexOfScalar(u8, item, '/') != null) {
        items[kept] = item;
        kept += 1;
    };
    return allocator.realloc(items, kept);
}

fn section(text: []const u8, heading: []const u8) ![]const u8 {
    const start = (std.mem.indexOf(u8, text, heading) orelse return error.MissingSection) + heading.len;
    const end = std.mem.indexOfPos(u8, text, start, "\n## ") orelse text.len;
    return text[start..end];
}

/// Reads the layer and module tables from the Layers section.
fn parseRules(allocator: Allocator, text: []const u8) !Rules {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var layers: std.ArrayList(Layer) = .empty;
    var grants: std.ArrayList(Grant) = .empty;
    var submodules: std.ArrayList(Submodule) = .empty;
    var units: std.ArrayList(Unit) = .empty;
    var test_only: std.ArrayList(TestOnly) = .empty;
    var table: enum { none, layers, modules, submodules, units, test_only } = .none;
    var lines = std.mem.splitScalar(u8, try section(text, layers_heading), '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (!std.mem.startsWith(u8, line, "|")) {
            table = .none;
            continue;
        }
        var cells = std.mem.splitScalar(u8, std.mem.trim(u8, line, "|"), '|');
        const first = std.mem.trim(u8, cells.next() orelse continue, " ");
        if (std.mem.startsWith(u8, first, "---")) continue;
        switch (table) {
            .none => table = if (std.mem.eql(u8, first, "Layer"))
                .layers
            else if (std.mem.eql(u8, first, "Module"))
                .modules
            else if (std.mem.eql(u8, first, "Submodule root"))
                .submodules
            else if (std.mem.eql(u8, first, "Tier"))
                .units
            else if (std.mem.eql(u8, first, "Test-only file"))
                .test_only
            else
                return error.UnknownTable,
            .layers => try layers.append(a, .{
                .name = first,
                .paths = try ticks(a, cells.next() orelse return error.ShortRow),
                .imports = try words(a, cells.next() orelse return error.ShortRow),
            }),
            .submodules => try submodules.append(a, .{
                .facade = std.mem.trim(u8, first, "` "),
                .directory = std.mem.trim(u8, cells.next() orelse return error.ShortRow, "` "),
            }),
            .units => try units.append(a, .{
                .tier = try std.fmt.parseInt(u8, first, 10),
                .paths = try ticks(a, cells.next() orelse return error.ShortRow),
            }),
            .modules => try grants.append(a, .{
                .module = std.mem.trim(u8, first, "` "),
                .importers = try ticks(a, cells.next() orelse return error.ShortRow),
            }),
            .test_only => {
                const importers = try ticks(a, cells.next() orelse return error.ShortRow);
                if (importers.len == 0) return error.NoImporters;
                try test_only.append(a, .{ .path = std.mem.trim(u8, first, "` "), .importers = importers });
            },
        }
    }
    if (layers.items.len == 0 or grants.items.len == 0 or units.items.len == 0 or test_only.items.len == 0) return error.MissingTable;
    const rules: Rules = .{ .layers = layers.items, .grants = grants.items, .submodules = submodules.items, .units = units.items, .test_only = test_only.items, .arena = arena };
    try rules.checkTiers();
    return rules;
}

/// The backticked items of a cell.
fn ticks(allocator: Allocator, cell: []const u8) ![][]const u8 {
    var items: std.ArrayList([]const u8) = .empty;
    errdefer items.deinit(allocator);
    var pieces = std.mem.splitScalar(u8, cell, '`');
    var inside = false;
    while (pieces.next()) |piece| : (inside = !inside) {
        if (inside) try items.append(allocator, piece);
    }
    return items.toOwnedSlice(allocator);
}

/// The comma-separated items of a cell, backticks dropped.
fn words(allocator: Allocator, cell: []const u8) ![]const []const u8 {
    var items: std.ArrayList([]const u8) = .empty;
    var pieces = std.mem.splitScalar(u8, cell, ',');
    while (pieces.next()) |piece| {
        const word = std.mem.trim(u8, piece, " `");
        if (word.len != 0) try items.append(allocator, word);
    }
    return items.items;
}

fn covered(named: []const []const u8, path: []const u8) bool {
    for (named) |prefix| {
        if (std.mem.eql(u8, prefix, path)) return true;
        if (files.inDirectory(path, prefix)) return true;
    }
    return false;
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |entry| if (std.mem.eql(u8, entry, item)) return true;
    return false;
}

/// Reports whether path is the layer's root: its first path naming a file.
fn isRoot(row: *const Layer, path: []const u8) bool {
    for (row.paths) |named| if (files.isZig(named)) return std.mem.eql(u8, named, path);
    return false;
}

/// Whether node lies inside a test declaration of source.
fn inTest(source: *const Source, node: Ast.Node.Index) bool {
    const tree = &source.tree;
    const token = tree.nodeMainToken(node);
    for (tree.rootDecls()) |decl| {
        if (token >= tree.firstToken(decl) and token <= tree.lastToken(decl)) return tree.nodeTag(decl) == .test_decl;
    }
    return false;
}

fn allowedImport(allocator: Allocator, rules: Rules, source: *const Source, node: Ast.Node.Index, target: []const u8) !bool {
    if (std.mem.eql(u8, target, "std") or std.mem.eql(u8, target, "builtin")) return true;
    const importer_path = source.path;
    const importer = rules.layerOf(importer_path) orelse return error.UnclassifiedSource;
    if (!files.isZig(target)) {
        if (std.mem.eql(u8, target, "uidiff_test_canvas") and !std.mem.eql(u8, importer.paths[0], testing_root)) {
            if (!inTest(source, node)) return false;
        }
        return contains(importer.imports, target) or rules.granted(target, importer_path);
    }
    const resolved = try std.fs.path.resolvePosix(allocator, &.{ std.fs.path.dirnamePosix(importer_path) orelse ".", target });
    defer allocator.free(resolved);
    const imported = rules.layerOf(resolved) orelse return false;
    const testing_file = std.mem.eql(u8, imported.paths[0], testing_root);
    if (rules.testOnly(resolved)) |row| {
        if (!inTest(source, node) or !covered(row.importers, importer_path)) return false;
        // A listed file in `src/testing/` belongs to `uidiff`, so its importers cross no layer.
        if (testing_file) return true;
    }
    if (testing_file and importer != imported) return false;
    if (importer == imported) if (try rules.unitOf(importer_path)) |importer_unit| {
        if (try rules.unitOf(resolved)) |imported_unit| {
            if (importer_unit != imported_unit and imported_unit.tier >= importer_unit.tier) return false;
        }
    };
    for (rules.submodules) |submodule| {
        const inside = files.inDirectory(importer_path, submodule.directory);
        const facade = std.mem.eql(u8, importer_path, submodule.facade);
        if (inside and std.mem.eql(u8, resolved, submodule.facade)) return false;
        if (files.inDirectory(resolved, submodule.directory) and !inside and !facade) return false;
    }
    // A file under a layer never imports that layer's own root.
    if (imported == importer) return !isRoot(imported, resolved);
    return isRoot(imported, resolved) and contains(importer.imports, imported.name);
}

fn checkSource(allocator: Allocator, rules: Rules, source: *const Source) !void {
    _ = try rules.unitOf(source.path);
    const tree = &source.tree;
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [2]Ast.Node.Index = undefined;
        if (tree.builtinCallParams(&buffer, node)) |params| {
            const name = tree.tokenSlice(tree.nodeMainToken(node));
            if (files.isImport(tree, node)) {
                const literal = files.importLiteral(tree, node) orelse return error.InvalidImport;
                const target = try std.zig.string_literal.parseAlloc(allocator, literal);
                defer allocator.free(target);
                if (!try allowedImport(allocator, rules, source, node, target)) return error.ForbiddenImport;
            } else if (std.mem.startsWith(u8, source.path, "src/") and std.mem.eql(u8, name, "@setRuntimeSafety")) {
                if (params.len != 1 or !std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(params[0])), "true"))
                    return error.RuntimeSafetyOptOut;
            } else if (std.mem.eql(u8, name, "@cImport") or std.mem.eql(u8, name, "@cInclude") or std.mem.eql(u8, name, "@extern")) {
                return error.ForeignDeclaration;
            }
        }
        var proto_buffer: [1]Ast.Node.Index = undefined;
        const linkage = if (tree.fullVarDecl(node)) |decl|
            decl.extern_export_token
        else if (tree.fullFnProto(&proto_buffer, node)) |proto|
            proto.extern_export_inline_token
        else
            null;
        if (linkage) |token| switch (tree.tokenTag(token)) {
            .keyword_extern => return error.ForeignDeclaration,
            .keyword_export => if (!rules.granted(export_row, source.path)) return error.ForeignDeclaration,
            else => {},
        };
    }
}

fn checkWithText(path: []const u8, text: [:0]const u8) !void {
    const allocator = testing.allocator;
    var rules = try parseRules(allocator, sample_agents);
    defer rules.deinit();
    var source = try files.fromText(allocator, path, try allocator.dupeSentinel(u8, text, 0));
    defer source.deinit(allocator);
    try checkSource(allocator, rules, &source);
}

fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn readAgents(allocator: Allocator) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(testing.io, agents_path, allocator, .limited(max_agents_bytes));
}

test "every file sits under a path AGENTS.md names, and every named path exists" {
    const io = testing.io;
    const allocator = testing.allocator;
    const text = try readAgents(allocator);
    defer allocator.free(text);
    var rules = try parseRules(allocator, text);
    defer rules.deinit();
    if (rules.missingTestOnlyPath(io)) |path| {
        std.debug.print("{s} names {s}, which does not exist\n", .{ agents_path, path });
        return error.MissingPath;
    }
    const named = try sectionPaths(allocator, text, layout_heading);
    defer allocator.free(named);
    try testing.expect(named.len > 0);
    for (named) |path| {
        std.Io.Dir.cwd().access(io, path, .{}) catch |err| {
            std.debug.print("{s} names {s}: {t}\n", .{ agents_path, path, err });
            return err;
        };
    }
    const paths = try files.listFiles(io, allocator);
    defer files.freeFiles(allocator, paths);
    for (paths) |path| if (!covered(named, path)) {
        std.debug.print("{s} is not under a path {s} names\n", .{ path, agents_path });
        return error.UnlistedFile;
    };
}

test "every source imports only its layer and permitted lower layers" {
    const io = testing.io;
    const allocator = testing.allocator;
    const text = try readAgents(allocator);
    defer allocator.free(text);
    var rules = try parseRules(allocator, text);
    defer rules.deinit();
    const paths = try files.listFiles(io, allocator);
    defer files.freeFiles(allocator, paths);
    var seen: usize = 0;
    for (paths) |path| {
        if (!files.isZig(path)) continue;
        var source = try files.parse(io, allocator, path);
        defer source.deinit(allocator);
        checkSource(allocator, rules, &source) catch |err| {
            std.debug.print("{s}: {t}\n", .{ path, err });
            return err;
        };
        seen += 1;
    }
    try testing.expect(seen > 0);
}

test "the guard rejects reverse imports, submodule imports, foreign bindings and non-literal imports" {
    const cases = [_]struct { path: []const u8, text: [:0]const u8, refused: ?anyerror = null }{
        .{ .path = "src/diff/span.zig", .text = "const fill = @import(\"regions/fill.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/regions/collector.zig", .text = "const regions = @import(\"../regions.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/regions/fill.zig", .text = "const regions = @import(\"../regions.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/regions.zig", .text = "const corners = @import(\"regions/rules/corners.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/regions/moves.zig", .text = "const device = @import(\"rules/device.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/regions/rules/pass.zig", .text = "const rules = @import(\"../rules.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/regions/rules/swaps.zig", .text = "const rules = @import(\"../rules.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/regions/rules/corners.zig", .text = "const rules = @import(\"../rules.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/regions/rules/logical.zig", .text = "const rules = @import(\"../rules.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/regions/rules/tabs.zig", .text = "const rules = @import(\"../rules.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/regions/rules/card_grid.zig", .text = "const rules = @import(\"../rules.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/regions/rules/margin.zig", .text = "const rules = @import(\"../rules.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/regions/rules/overlay.zig", .text = "const rules = @import(\"../rules.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/regions/rules/device.zig", .text = "const rules = @import(\"../rules.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/regions/rules/scrim.zig", .text = "const rules = @import(\"../rules.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/regions/rules/text_lines.zig", .text = "const rules = @import(\"../rules.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff.zig", .text = "const motion = @import(\"diff/span/motion.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/span/unpaired.zig", .text = "const span = @import(\"../span.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/span/workspace.zig", .text = "const span = @import(\"../span.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/span/bands.zig", .text = "const span = @import(\"../span.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/span.zig", .text = "const distance = @import(\"detect/distance.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/detect/change.zig", .text = "const detect = @import(\"../detect.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/rows.zig", .text = "const cli = @import(\"../cli/main.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/rows.zig", .text = "const diff = @import(\"../diff.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/rows.zig", .text = "const labels = @import(\"../annotate/labels.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/rows.zig", .text = "const codec = @import(\"../codec.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/root.zig", .text = "const rows = @import(\"diff/rows.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/value/image.zig", .text = "const values = @import(\"../value.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "bench/main.zig", .text = "const codec = @import(\"../src/codec.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "tests/e2e.zig", .text = "const report = @import(\"../src/report.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/root.zig", .text = "const png = @import(\"codec/png.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/codec/webp.zig", .text = "const codec = @import(\"../codec.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/codec.zig", .text = "const decoder = @import(\"codec/png/decoder.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/codec/png/decoder.zig", .text = "const png = @import(\"../png.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/codec/png.zig", .text = "const c = @import(\"stb_c\");", .refused = error.ForbiddenImport },
        .{ .path = "src/cli/status.zig", .text = "const cli = @import(\"../cli.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/cli/status.zig", .text = "const codec = @import(\"../codec.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "tests/e2e.zig", .text = "const cases = @import(\"cases\");", .refused = error.ForbiddenImport },
        .{ .path = "src/annotate/geometry.zig", .text = "extern \"c\" fn encode() void;", .refused = error.ForeignDeclaration },
        .{ .path = "src/codec/webp.zig", .text = "extern \"c\" fn decode() void;", .refused = error.ForeignDeclaration },
        .{ .path = "src/codec.zig", .text = "const c = @cImport(@cInclude(\"image.h\"));", .refused = error.ForeignDeclaration },
        .{ .path = "src/diff.zig", .text = "export fn hook() void {}", .refused = error.ForeignDeclaration },
        .{ .path = "src/root.zig", .text = "const name = \"diff.zig\";\nconst diff = @import(name);", .refused = error.InvalidImport },
        .{ .path = "src/root.zig", .text = "const diff = @import(\"diff.zig\", \"value.zig\");", .refused = error.InvalidImport },
        .{ .path = "src/root.zig", .text = "const diff = @import();", .refused = error.InvalidImport },
        .{ .path = "src/annotate/drawing/canvas.zig", .text = "const ribbons = @import(\"../ribbons.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/annotate/geometry.zig", .text = "const drawing = @import(\"drawing.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/annotate/ribbons.zig", .text = "const badges = @import(\"badges.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/annotate/sheet/plan.zig", .text = "const canvas = @import(\"../drawing/canvas.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/annotate/sheet/plan.zig", .text = "const sheet = @import(\"../sheet.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/annotate/unlisted.zig", .text = "", .refused = error.UntieredSource },
        .{ .path = "src/annotate/ribbons.zig", .text = "const drawing = @import(\"drawing.zig\");" },
        .{ .path = "src/annotate/sheet/plan.zig", .text = "const drawing = @import(\"../drawing.zig\");" },
        .{ .path = "src/annotate/sheet.zig", .text = "const plan = @import(\"sheet/plan.zig\");" },
        .{ .path = "src/codec/png/stb.zig", .text = "const c = @import(\"stb_c\");\nexport fn hook() void {}" },
        .{ .path = "src/root.zig", .text = "const codec = @import(\"codec.zig\");" },
        .{ .path = "src/codec.zig", .text = "const png = @import(\"codec/png.zig\");" },
        .{ .path = "src/codec/png.zig", .text = "const decoder = @import(\"png/decoder.zig\");" },
        .{ .path = "src/codec/png/decoder.zig", .text = "const scanlines = @import(\"scanlines.zig\");" },
        .{ .path = "src/diff/regions.zig", .text = "const fill = @import(\"regions/fill.zig\");" },
        .{ .path = "src/diff/regions/collector.zig", .text = "const candidate = @import(\"candidate.zig\");" },
        .{ .path = "src/diff/regions/fill.zig", .text = "const Collector = @import(\"collector.zig\").Collector;" },
        .{ .path = "src/diff/regions.zig", .text = "const rules = @import(\"regions/rules.zig\");" },
        .{ .path = "src/diff/regions/rules.zig", .text = "const corners = @import(\"rules/corners.zig\");" },
        .{ .path = "src/diff/regions/rules/margin.zig", .text = "const collector = @import(\"../collector.zig\");" },
        .{ .path = "src/diff/span.zig", .text = "const regions = @import(\"regions.zig\");" },
        .{ .path = "src/diff/rows.zig", .text = "const values = @import(\"../value.zig\");" },
        .{ .path = "src/diff.zig", .text = "const rows = @import(\"diff/rows.zig\");" },
        .{ .path = "src/root.zig", .text = "const diff = @import(\"diff.zig\");" },
        .{ .path = "tests/fuzz/decode.zig", .text = "const cases = @import(\"cases\");" },
        .{ .path = "tests/e2e.zig", .text = "const cases = @import(\"fixtures/cases.zig\");" },
    };
    for (cases) |case| {
        const result = checkWithText(case.path, case.text);
        if (case.refused) |refused| try testing.expectError(refused, result) else try result;
    }
}

test "diff units only import lower tiers, testing code stays in test scope and test-only files in their importers' tests" {
    const cases = [_]struct { path: []const u8, text: [:0]const u8, refused: ?anyerror = null }{
        .{ .path = "src/diff/detect.zig", .text = "const regions = @import(\"regions.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/detect/coverage.zig", .text = "const span = @import(\"../span.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/regions/moves.zig", .text = "test { _ = @import(\"../span.zig\"); }", .refused = error.ForbiddenImport },
        .{ .path = "src/codec/jpeg.zig", .text = "const sample = @import(\"../testing/jpeg.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/codec/jpeg.zig", .text = "test { _ = @import(\"../testing/jpeg.zig\"); }" },
        .{ .path = "src/codec.zig", .text = "test { _ = @import(\"testing/jpeg.zig\"); }", .refused = error.ForbiddenImport },
        .{ .path = "src/codec/png/decoder.zig", .text = "const streams = @import(\"streams.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/codec/png/decoder.zig", .text = "test { _ = @import(\"streams.zig\"); }" },
        .{ .path = "src/codec/png/scanlines.zig", .text = "test { _ = @import(\"streams.zig\"); }", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/rows/assembly.zig", .text = "test { _ = @import(\"../../testing.zig\"); }", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/rows/assembly.zig", .text = "test { _ = @import(\"../../testing/canvas.zig\"); }", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/rows/assembly.zig", .text = "test { _ = @import(\"../../testing/expect.zig\"); }", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/rows/assembly.zig", .text = "test { _ = @import(\"../../testing/fuzz.zig\"); }", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/rows/assembly.zig", .text = "const canvas = @import(\"uidiff_test_canvas\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/rows/assembly.zig", .text = "test { _ = @import(\"uidiff_test_canvas\"); }" },
        .{ .path = "src/annotate/ribbons.zig", .text = "const canvas = @import(\"uidiff_test_canvas\");", .refused = error.ForbiddenImport },
        .{ .path = "src/annotate/ribbons.zig", .text = "test { _ = @import(\"uidiff_test_canvas\"); }" },
        .{ .path = "tests/decode.zig", .text = "const sample = @import(\"../src/testing/jpeg.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "tests/decode.zig", .text = "test { _ = @import(\"../src/testing/canvas.zig\"); }", .refused = error.ForbiddenImport },
        .{ .path = "src/testing/expect.zig", .text = "const api = @import(\"../root.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "bench/main.zig", .text = "const fixtures = @import(\"uidiff_testing\");", .refused = error.ForbiddenImport },
        .{ .path = "tests/decode.zig", .text = "const fixtures = @import(\"uidiff_testing\");" },
        .{ .path = "bench/main.zig", .text = "const sample = @import(\"../src/testing/jpeg.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/codec/jpeg.zig", .text = "fn f() void { _ = @import(\"../testing/jpeg.zig\"); }", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/rows.zig", .text = "const regions = @import(\"regions.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/regions/rules/logical.zig", .text = "test { _ = @import(\"../../rows.zig\"); }", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/mask.zig", .text = "const pixel = @import(\"pixel.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/extra.zig", .text = "const pixel = @import(\"pixel.zig\");", .refused = error.UntieredSource },
        .{ .path = "src/diff/cards.zig", .text = "const columns = @import(\"columns.zig\");", .refused = error.ForbiddenImport },
        .{ .path = "src/diff/detect.zig", .text = "const mask = @import(\"mask.zig\");" },
        .{ .path = "src/diff/detect.zig", .text = "const change = @import(\"detect/change.zig\");" },
        .{ .path = "src/diff/detect/change.zig", .text = "const coverage = @import(\"coverage.zig\");" },
        .{ .path = "src/diff/span/unpaired.zig", .text = "const detect = @import(\"../detect.zig\");" },
        .{ .path = "src/diff/rows/band.zig", .text = "const search = @import(\"search.zig\");" },
        .{ .path = "src/diff/span.zig", .text = "const motion = @import(\"span/motion.zig\");" },
        .{ .path = "src/diff/span/motion.zig", .text = "const rows = @import(\"../rows.zig\");" },
        .{ .path = "src/diff/span/unpaired.zig", .text = "const motion = @import(\"motion.zig\");" },
        .{ .path = "src/diff/span/bands.zig", .text = "const workspace = @import(\"workspace.zig\");" },
        .{ .path = "src/diff/span/workspace.zig", .text = "const rows = @import(\"../rows.zig\");" },
    };
    for (cases) |case| {
        const result = checkWithText(case.path, case.text);
        if (case.refused) |refused| try testing.expectError(refused, result) else try result;
    }
}

test "layout paths come only from the layout section" {
    const named = try sectionPaths(testing.allocator, "# x\n`a/b`\n## Layout\n- `src/` and `uidiff` and `tests/x.zig`\n## Gates\n- `c/d`\n", layout_heading);
    defer testing.allocator.free(named);
    try testing.expectEqual(@as(usize, 2), named.len);
    try testing.expect(covered(named, "src/a/b.zig") and covered(named, "tests/x.zig") and !covered(named, "tests/y.zig"));
}

test "source safety check rejects literal and computed opt-outs" {
    const path = "src/diff.zig";
    try testing.expectError(error.RuntimeSafetyOptOut, checkWithText(path, "fn f() void { @setRuntimeSafety(false); }"));
    try testing.expectError(error.RuntimeSafetyOptOut, checkWithText(path, "const enabled = false; fn f() void { @setRuntimeSafety(enabled); }"));
    try checkWithText(path, "fn f() void { @setRuntimeSafety(true); } // @setRuntimeSafety(false)");
}

test "a tier row tiers the layer directory holding it and must sit in one" {
    const layers_text =
        \\## Layers
        \\| Layer | Paths | May import |
        \\| --- | --- | --- |
        \\| fresh | `src/fresh.zig` `src/fresh/` | |
        \\
        \\| Module | Importers |
        \\| --- | --- |
        \\| `named` | `src/fresh/` |
        \\
        \\| Test-only file | Importers |
        \\| --- | --- |
        \\| `src/fresh/two.zig` | `src/fresh/deep/one.zig` |
        \\
        \\
    ;
    var rules = try parseRules(testing.allocator, layers_text ++
        \\| Tier | Paths | Holds |
        \\| --- | --- | --- |
        \\| 0 | `src/fresh/deep/one.zig` | |
    );
    defer rules.deinit();
    try testing.expect(try rules.unitOf("src/fresh/deep/one.zig") != null);
    try testing.expectError(error.UntieredSource, rules.unitOf("src/fresh/other.zig"));
    try testing.expectEqual(null, try rules.unitOf("src/fresh.zig"));
    try testing.expectError(error.TierOutsideLayer, parseRules(testing.allocator, layers_text ++
        \\| Tier | Paths | Holds |
        \\| --- | --- | --- |
        \\| 0 | `src/loose.zig` | |
    ));
}

test "the test-only table must be present, name importers and name files that exist" {
    const head =
        \\## Layers
        \\| Layer | Paths | May import |
        \\| --- | --- | --- |
        \\| codec | `src/codec.zig` `src/codec/` | |
        \\
        \\| Module | Importers |
        \\| --- | --- |
        \\| `named` | `src/codec/` |
        \\
        \\| Tier | Paths | Holds |
        \\| --- | --- | --- |
        \\| 0 | `src/codec/png.zig` | |
        \\
        \\| Test-only file | Importers |
        \\| --- | --- |
        \\
    ;
    try testing.expectError(error.MissingTable, parseRules(testing.allocator, head));
    try testing.expectError(error.NoImporters, parseRules(testing.allocator, head ++ "| `src/codec/png/streams.zig` | |\n"));
    var listed = try parseRules(testing.allocator, head ++ "| `src/codec/png/streams.zig` | `src/codec/png/decoder.zig` |\n");
    defer listed.deinit();
    try testing.expectEqual(null, listed.missingTestOnlyPath(testing.io));
    var misspelled = try parseRules(testing.allocator, head ++ "| `src/codec/png/stream.zig` | `src/codec/png/decoder.zig` |\n");
    defer misspelled.deinit();
    try testing.expectEqualStrings("src/codec/png/stream.zig", misspelled.missingTestOnlyPath(testing.io).?);
    var unknown_importer = try parseRules(testing.allocator, head ++ "| `src/codec/png/streams.zig` | `src/codec/png/decode.zig` |\n");
    defer unknown_importer.deinit();
    try testing.expectEqualStrings("src/codec/png/decode.zig", unknown_importer.missingTestOnlyPath(testing.io).?);
}

test {
    std.testing.refAllDecls(@This());
}
