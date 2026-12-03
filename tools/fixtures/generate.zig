//! Draws reproducible synthetic pages and writes their encoded pairs and expected reports.
const std = @import("std");
const uidiff = @import("uidiff");
const png_format = @import("png_format");
const cases = @import("fixture_cases");
const encode = @import("encode.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const report = uidiff.report;

const Pixel = uidiff.Pixel;
const Palette = struct { background: u8, chrome: u8, field: u8, ink: u8, highlight: u8 };
/// A rectangle in logical pixels.
const LogicalRect = struct { x: usize, y: usize, width: usize, height: usize };
/// The block a settings case moves, in device pixels: the inserted card's
/// columns, the before rows that shift, and the rows of those holding ink.
/// The comparison may trim blank rows at either end, never ink.
const MovedBlock = struct { x: usize, width: usize, first: usize, end: usize, ink_first: usize, ink_end: usize };
const Canvas = struct {
    pixels: []Pixel,
    width: usize,
    height: usize,

    fn init(allocator: Allocator, spec: cases.Case) Allocator.Error!Canvas {
        const width = spec.deviceWidth();
        const height = spec.deviceHeight();
        return .{ .width = width, .height = height, .pixels = try allocator.alloc(Pixel, width * height) };
    }

    fn rows(self: Canvas, first: usize, end: usize) []Pixel {
        return self.pixels[first * cases.scale * self.width .. end * cases.scale * self.width];
    }

    /// Opens row_step rows at insert_y by shifting source's rows down to end,
    /// filling the opened rows with source's row at insert_y.
    fn insertRows(self: Canvas, source: Canvas, end: usize) void {
        @memcpy(self.rows(insert_y + row_step, end), source.rows(insert_y, end - row_step));
        const backdrop = source.rows(insert_y, insert_y + 1);
        for (insert_y..insert_y + row_step) |y| @memcpy(self.rows(y, y + 1), backdrop);
    }

    fn copyColumn(self: Canvas, source: Canvas, left: usize, first: usize, shift: usize) void {
        const x = left * cases.scale;
        const shift_px = shift * cases.scale;
        for ((first + shift) * cases.scale..self.height) |y| {
            const target_index = y * self.width + x;
            const source_index = (y - shift_px) * self.width + x;
            @memcpy(self.pixels[target_index..][0 .. self.width - x], source.pixels[source_index..][0 .. self.width - x]);
        }
    }

    fn paint(self: Canvas, rect: LogicalRect, tone: u8) void {
        self.paintColor(rect, gray(tone));
    }

    fn paintColor(self: Canvas, rect: LogicalRect, color: Pixel) void {
        const scale = cases.scale;
        const x = rect.x * scale;
        const width = rect.width * scale;
        for (rect.y * scale..(rect.y + rect.height) * scale) |y|
            @memset(self.pixels[y * self.width + x ..][0..width], color);
    }

    /// Measures the block of rows first..end within columns, whose rows not
    /// filled with the background hold ink.
    fn movedBlock(self: Canvas, columns: LogicalRect, first: usize, end: usize, background: u8) MovedBlock {
        const scale = cases.scale;
        const x = columns.x * scale;
        const width = columns.width * scale;
        var block: MovedBlock = .{ .x = x, .width = width, .first = first * scale, .end = end * scale, .ink_first = end * scale, .ink_end = first * scale };
        for (block.first..block.end) |y| {
            for (self.pixels[y * self.width + x ..][0..width]) |pixel| {
                if (std.meta.eql(pixel, gray(background))) continue;
                block.ink_first = @min(block.ink_first, y);
                block.ink_end = y + 1;
                break;
            }
        }
        return block;
    }

    fn image(self: Canvas) uidiff.Image {
        return .{ .pixels = self.pixels, .width = self.width, .height = self.height };
    }
};

const MainError = std.process.Args.ToSliceError || Allocator.Error || encode.EncodeError || uidiff.EncodeError ||
    Io.Dir.CreateDirPathError || Io.Dir.CreateDirPathOpenError || Io.Dir.WriteFileError || uidiff.CompareError ||
    error{ InvalidArguments, UnexpectedMoves };

const seed = 0x7c2a_4f91;
const margin = 16;
/// Inserted and text widths round down to a multiple of this many logical pixels.
const width_alignment = 4;
const header_height = 48;
const first_row = 64;
const row_step = 48;
const insert_y = first_row + 2 * row_step;
const input_width = 128;
const input_height = 16;
const input_offset = 24;
const banner_height = 40;
const page_icon: LogicalRect = .{ .x = 16, .y = 16, .width = 24, .height = 16 };
const settings_shift = 304; // Keep the JPEG pair on an 8-device-pixel block boundary.
const footer_height = 32;
const repeated_height = 8;
const heading_height = 12;
const scroll_rows = @divFloor(40, cases.scale);
const red: Pixel = .{ 224, 0, 0, 255 };
const banner_text: LogicalRect = .{ .x = 16, .y = 12, .width = 96, .height = 8 };
const banner_field: LogicalRect = .{ .x = 16, .y = 24, .width = 64, .height = 4 };
const sixteen_bits = 16;

/// Writes the fixture set into the directory named by the only argument.
pub fn main(init: std.process.Init) MainError!void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.InvalidArguments;
    var out = try Io.Dir.cwd().createDirPathOpen(init.io, args[1], .{});
    defer out.close(init.io);
    inline for (cases.all) |spec| try generate(init.io, init.gpa, out, spec);
    inline for (cases.claims) |claim| try writeClaim(init.io, init.gpa, out, claim);
}

fn generate(io: Io, allocator: Allocator, out: Io.Dir, comptime spec: cases.Case) MainError!void {
    const base = try Canvas.init(allocator, spec);
    defer allocator.free(base.pixels);
    const edited = try Canvas.init(allocator, spec);
    defer allocator.free(edited.pixels);

    const palette: Palette = switch (spec.theme) {
        .light => .{ .background = 248, .chrome = 218, .field = 196, .ink = 80, .highlight = 104 },
        .dark => .{ .background = 28, .chrome = 50, .field = 65, .ink = 183, .highlight = 156 },
    };
    const edit: LogicalRect = .{ .x = spec.sidebar + margin, .y = first_row + input_offset, .width = input_width, .height = input_height };
    const settings = spec.change == .column_insert or spec.change == .moved_heading;
    const inserted: LogicalRect = .{
        .x = spec.sidebar + margin,
        .y = insert_y,
        .width = std.mem.alignBackward(usize, spec.width - spec.sidebar - margin * 2, width_alignment),
        .height = if (settings) settings_shift else row_step,
    };
    if (spec.change == .identical) {
        @memset(base.pixels, gray(255));
    } else {
        drawPage(base, spec, palette);
    }
    if (settings) {
        base.paint(stripe(spec), palette.chrome);
        base.paint(.{ .x = @divFloor(spec.sidebar, 2), .y = header_height, .width = 8, .height = spec.height - header_height }, palette.background);
        for (0..12) |i| base.paint(.{ .x = @divFloor(spec.sidebar, 2) + 16, .y = 56 + i * 24, .width = 32, .height = 8 }, palette.field);
    }
    const cutoff = spec.height -| inserted.height;
    const heading_x = spec.sidebar + margin + 304;
    const heading_y = cutoff -| 32;
    if (spec.change == .moved_heading) paintHeading(base, heading_x, heading_y, palette, .before);
    const label: LogicalRect = .{ .x = spec.sidebar + margin, .y = cutoff -| 16, .width = 72, .height = repeated_height };
    if (spec.change == .repeated_tail) {
        base.paint(.{ .x = spec.sidebar, .y = cutoff - 32, .width = spec.width - spec.sidebar, .height = inserted.height + 32 }, palette.background);
        base.paint(.{ .x = label.x + 104, .y = cutoff - 28, .width = 64, .height = 8 }, palette.ink);
        base.paint(label, palette.ink + 1);
        base.paint(.{ .x = label.x + 120, .y = cutoff + 4, .width = 104, .height = 16 }, palette.field);
        base.paint(.{ .x = label.x, .y = cutoff + 24, .width = label.width, .height = label.height }, palette.ink);
    }
    const footer = spec.height - footer_height;
    if (spec.change == .footer_insert) {
        base.paint(.{ .x = 0, .y = footer, .width = spec.width, .height = footer_height }, palette.chrome);
        base.paint(.{ .x = spec.sidebar + margin, .y = footer + 8, .width = 64, .height = 8 }, palette.ink);
        base.paint(.{ .x = spec.sidebar + 88, .y = footer - 24, .width = 80, .height = 16 }, palette.ink);
    }
    const revealed: LogicalRect = .{ .x = spec.sidebar + margin, .y = spec.height - 16, .width = 24, .height = 8 };
    @memcpy(edited.pixels, base.pixels);
    switch (spec.change) {
        .identical => {},
        .edit => edited.paint(edit, palette.highlight),
        .insert, .repeated_tail => {
            edited.insertRows(base, spec.height);
            edited.paint(inserted, palette.highlight);
            edited.paint(.{ .x = inserted.x + 16, .y = insert_y + 12, .width = 64, .height = 4 }, palette.ink);
            edited.paint(.{ .x = inserted.x + 16, .y = insert_y + 28, .width = 96, .height = 8 }, palette.field);
            if (spec.change == .repeated_tail) {
                var moved_label = label;
                moved_label.y += inserted.height;
                edited.paint(moved_label, palette.ink);
            }
        },
        .column_insert, .moved_heading => {
            edited.copyColumn(base, spec.sidebar, insert_y, inserted.height);
            edited.paint(.{ .x = spec.sidebar, .y = insert_y, .width = spec.width - spec.sidebar, .height = inserted.height }, palette.background);
            edited.paint(inserted, palette.highlight);
            // A sub-threshold sidebar tint makes this pair exercise partitioning.
            edited.paint(stripe(spec), palette.chrome + 1);
            if (spec.change == .moved_heading) paintHeading(edited, heading_x, heading_y + inserted.height, palette, .after);
        },
        .footer_insert => {
            edited.insertRows(base, footer);
            edited.paint(inserted, palette.highlight);
        },
        .scroll_up => {
            @memcpy(edited.rows(0, spec.height - scroll_rows), base.rows(scroll_rows, spec.height));
            edited.paint(.{ .x = 0, .y = spec.height - scroll_rows, .width = spec.width, .height = scroll_rows }, palette.background);
            edited.paint(.{ .x = 0, .y = spec.height - scroll_rows, .width = spec.sidebar, .height = scroll_rows }, palette.chrome);
            edited.paintColor(revealed, red);
        },
        .banner_added, .banner_removed => {
            @memcpy(edited.rows(banner_height, spec.height), base.rows(0, spec.height - banner_height));
            edited.paint(.{ .x = 0, .y = 0, .width = spec.width, .height = banner_height }, palette.highlight);
            edited.paint(banner_text, palette.ink);
            edited.paint(banner_field, palette.field);
            if (spec.change == .banner_removed) {
                const tail = spec.height - banner_height;
                base.paint(.{ .x = spec.sidebar, .y = tail, .width = spec.width - spec.sidebar, .height = banner_height }, palette.background);
                base.paintColor(revealed, red);
            }
        },
    }
    const before = if (spec.change == .banner_removed) edited else base;
    const after = if (spec.change == .banner_removed) base else edited;

    try out.createDirPath(io, spec.name);
    inline for (comptime std.meta.tags(cases.Format)) |format| {
        try save(io, allocator, out, spec.file(.before, format), format, before);
        try save(io, allocator, out, spec.file(.after, format), format, after);
    }
    const banner = unite(banner_text, banner_field);
    const regions: []const report.Region = switch (spec.change) {
        .identical => &.{},
        .insert, .column_insert, .footer_insert, .repeated_tail, .moved_heading => &.{.{ .number = 1, .kind = .inserted, .before = null, .after = padded(inserted) }},
        .edit => &.{.{ .number = 1, .kind = .changed, .before = padded(edit), .after = padded(edit) }},
        .banner_added => &.{.{ .number = 1, .kind = .inserted, .before = null, .after = padded(banner) }},
        .banner_removed => &.{.{ .number = 1, .kind = .removed, .before = padded(banner), .after = null }},
        .scroll_up => &.{.{ .number = 1, .kind = .removed, .before = padded(.{ .x = page_icon.x, .y = page_icon.y, .width = page_icon.width, .height = scroll_rows - page_icon.y }), .after = null }},
    };
    // The block painted below the old viewport scrolls into view: it is
    // listed as revealed, never as a region.
    const shown: []const report.Revealed = switch (spec.change) {
        .banner_removed, .scroll_up => &.{.{ .after = scaled(revealed) }},
        else => &.{},
    };
    var comparison = try uidiff.compare(allocator, .{ .before = before.image(), .after = after.image() }, .{ .scale = .{ .factor = cases.scale } });
    defer comparison.deinit(allocator);
    const moves = try allocator.alloc(report.Move, comparison.moves.len);
    defer allocator.free(moves);
    for (moves, comparison.moves) |*move, found| move.* = .convert(found);
    const block: ?MovedBlock = if (settings) base.movedBlock(inserted, insert_y, cutoff, palette.background) else null;
    try checkMoves(comparison.moves, drawnShift(spec.change), block);
    const expected: report.Report = .{ .version = report.version, .regions = regions, .width = base.width, .height = base.height, .moves = moves, .revealed = shown };
    var output = Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    try std.json.Stringify.value(expected, .{ .whitespace = .indent_2 }, &output.writer);
    try output.writer.writeByte('\n');
    try out.writeFile(io, .{ .sub_path = spec.expectedFile(), .data = output.written() });
}

/// Encodes a one-pixel PNG, then rewrites its header to claim the case's
/// size at 16 bits per channel.
fn writeClaim(io: Io, allocator: Allocator, out: Io.Dir, comptime claim: cases.Claim) MainError!void {
    var output = Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    // A nonopaque pixel forces an RGBA header for the forged 16-bit image.
    try uidiff.encodePng(allocator, .{ .width = 1, .height = 1, .pixels = &.{.{ 0, 0, 0, 0 }} }, &output.writer);
    const bytes = output.written();
    png_format.writeDimensions(bytes[png_format.dimensions_offset..][0..png_format.dimensions_bytes], claim.width, claim.height);
    bytes[png_format.profile_offset] = sixteen_bits;
    png_format.rewriteHeaderCrc(bytes[0..png_format.header_end]);
    try out.writeFile(io, .{ .sub_path = claim.file(), .data = bytes });
}

fn drawPage(canvas: Canvas, spec: cases.Case, palette: Palette) void {
    @memset(canvas.pixels, gray(palette.background));
    canvas.paint(.{ .x = 0, .y = 0, .width = spec.width, .height = header_height }, palette.chrome);
    canvas.paint(page_icon, palette.ink);
    canvas.paint(.{ .x = 56, .y = 20, .width = 96, .height = 8 }, palette.ink);
    canvas.paint(.{ .x = 0, .y = header_height, .width = spec.sidebar, .height = spec.height - header_height }, palette.chrome);
    for (0..3) |i| {
        canvas.paint(.{ .x = 8, .y = 64 + i * 16, .width = spec.sidebar - 16, .height = 8 }, palette.field);
    }

    var random = std.Random.DefaultPrng.init(seed);
    const x = spec.sidebar + margin;
    const usable = spec.width - x - margin;
    var y: usize = first_row;
    while (y + row_step <= spec.height) : (y += row_step) {
        const text_width = std.mem.alignBackward(usize, @min(usable, 48 + random.random().uintLessThan(u32, 112)), width_alignment);
        canvas.paint(.{ .x = x, .y = y + 4, .width = text_width, .height = 4 }, palette.ink);
        canvas.paint(.{ .x = x, .y = y + 12, .width = std.mem.alignBackward(usize, @divFloor(text_width, 2) + 8, width_alignment), .height = 4 }, palette.field);
        canvas.paint(.{ .x = x, .y = y + input_offset, .width = input_width, .height = input_height }, palette.field);
        if (usable >= 240) canvas.paint(.{ .x = x + 160, .y = y + input_offset, .width = 80, .height = input_height }, palette.chrome);
    }
}

fn paintHeading(canvas: Canvas, x: usize, y: usize, palette: Palette, side: cases.Side) void {
    const low: u8 = @intCast(@divFloor(5 * @as(u16, palette.ink) + 3 * @as(u16, palette.background), 8));
    const high: u8 = @intCast(@divFloor(3 * @as(u16, palette.ink) + 5 * @as(u16, palette.background), 8));
    const left = if (side == .before) low else high;
    const right = if (side == .before) high else low;
    for (0..5) |glyph| {
        const start = x + glyph * 5;
        canvas.paint(.{ .x = start, .y = y, .width = 1, .height = heading_height }, left);
        canvas.paint(.{ .x = start + 1, .y = y, .width = 1, .height = heading_height }, palette.ink);
        canvas.paint(.{ .x = start + 2, .y = y, .width = 1, .height = heading_height }, right);
    }
}

/// The vertical displacement a case draws, in logical pixels, or null when nothing moves.
fn drawnShift(change: cases.Change) ?isize {
    return switch (change) {
        .identical, .edit => null,
        .insert, .footer_insert, .repeated_tail => row_step,
        .column_insert, .moved_heading => settings_shift,
        .banner_added => banner_height,
        .banner_removed => -banner_height,
        .scroll_up => -@as(isize, scroll_rows),
    };
}

/// The drawing fixes how far the rows moved and, where it moves one block,
/// its columns and the rows the move must cover and stay within.
fn checkMoves(moves: []const uidiff.Move, shift: ?isize, block: ?MovedBlock) error{UnexpectedMoves}!void {
    const expected = shift orelse return if (moves.len == 0) {} else error.UnexpectedMoves;
    if (moves.len != 1) return error.UnexpectedMoves;
    const move = moves[0];
    if (move.displacement() != expected * cases.scale or move.before.height != move.after.height) return error.UnexpectedMoves;
    const drawn = block orelse return;
    const end = move.before.end();
    if (move.columns.x != drawn.x or move.columns.width != drawn.width) return error.UnexpectedMoves;
    if (move.before.y < drawn.first or move.before.y > drawn.ink_first or end < drawn.ink_end or end > drawn.end) return error.UnexpectedMoves;
}

/// The settings cases' left sidebar stripe, which their edit tints.
fn stripe(spec: cases.Case) LogicalRect {
    return .{ .x = 0, .y = header_height, .width = 8, .height = spec.height - header_height };
}

fn gray(tone: u8) Pixel {
    return .{ tone, tone, tone, 255 };
}

fn unite(a: LogicalRect, b: LogicalRect) LogicalRect {
    const x = @min(a.x, b.x);
    const y = @min(a.y, b.y);
    return .{ .x = x, .y = y, .width = @max(a.x + a.width, b.x + b.width) - x, .height = @max(a.y + a.height, b.y + b.height) - y };
}

/// Pads a rectangle the way the comparison does. Every drawn change is at
/// least the padding away from the image edges, so no clipping applies.
fn padded(rect: LogicalRect) report.Box {
    const space = uidiff.region_padding;
    return scaled(.{ .x = rect.x - space, .y = rect.y - space, .width = rect.width + 2 * space, .height = rect.height + 2 * space });
}

/// Converts a drawn rectangle to device pixels.
fn scaled(rect: LogicalRect) report.Box {
    const scale = cases.scale;
    return .{ .x = rect.x * scale, .y = rect.y * scale, .width = rect.width * scale, .height = rect.height * scale };
}

fn save(io: Io, allocator: Allocator, out: Io.Dir, path: []const u8, format: cases.Format, canvas: Canvas) MainError!void {
    var output = Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    try encode.write(allocator, format, canvas.image(), &output.writer);
    try out.writeFile(io, .{ .sub_path = path, .data = output.written() });
}

test "moves must match the drawn block's columns and cover its ink" {
    const block: MovedBlock = .{ .x = 40, .width = 100, .first = 20, .end = 120, .ink_first = 28, .ink_end = 112 };
    const shift = 10;
    const valid: uidiff.Move = .{ .before = .{ .y = 24, .height = 92 }, .after = .{ .y = 24 + shift * cases.scale, .height = 92 }, .columns = .{ .x = 40, .width = 100 } };
    try checkMoves(&.{valid}, shift, block);
    var invalid: [4]uidiff.Move = @splat(valid);
    invalid[0].columns.x = 41;
    invalid[1].columns.width = 99;
    invalid[2].before.y = 29;
    invalid[2].after.y = 29 + shift * cases.scale;
    invalid[3].before.height = 97;
    invalid[3].after.height = 97;
    for (invalid) |move| try std.testing.expectError(error.UnexpectedMoves, checkMoves(&.{move}, shift, block));
}

test "the fixtures' Side has uidiff.Side's names in its order" {
    const expected: []const [:0]const u8 = std.meta.fieldNames(uidiff.Side);
    const actual: []const [:0]const u8 = std.meta.fieldNames(cases.Side);
    try std.testing.expectEqualDeep(expected, actual);
}

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(encode);
}
