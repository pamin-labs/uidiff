//! Bitmap glyphs, typographic metrics, and formatted sheet labels.
const std = @import("std");
const copy = @import("copy.zig");
const geometry = @import("../geometry.zig");

/// An embedded glyph atlas and its metrics.
pub const Face = enum {
    regular,
    bold,

    /// Returns the row height for the requested font size.
    pub fn height(self: Face, size: usize) usize {
        const metrics = faces.get(self);
        return @divCeil(metrics.height * size, metrics.em);
    }

    /// The rasterized font's native size.
    pub fn em(self: Face) usize {
        return faces.get(self).em;
    }
};

/// A formatted sheet label stored without heap allocation.
pub const Text = struct {
    data: [96]u8 = undefined,
    len: usize = 0,

    /// Formats a label. A comptime check bounds the label by template's
    /// text, each integer argument at its type's widest and each string
    /// argument at copy.max_word_len, so every label fits the buffer.
    /// Asserts each string argument is no longer than copy.max_word_len.
    pub fn format(comptime template: []const u8, args: anytype) Text {
        comptime std.debug.assert(maxLen(template, @TypeOf(args)) <= @as(Text, .{}).data.len);
        inline for (args) |arg| switch (@typeInfo(@TypeOf(arg))) {
            .pointer => std.debug.assert(arg.len <= copy.max_word_len),
            else => {},
        };
        var result: Text = .{};
        // The comptime check above rules out a label longer than data.
        result.len = (std.fmt.bufPrint(&result.data, template, args) catch unreachable).len;
        return result;
    }

    /// Borrows the formatted label.
    pub fn bytes(self: *const Text) []const u8 {
        return self.data[0..self.len];
    }
};

/// One built-in glyph's metrics, in atlas pixels, and its 4-bit coverage.
pub const Glyph = struct {
    advance: u8,
    /// Columns from the pen to the first coverage column.
    bearing: u8,
    /// Rows from the line top to the first coverage row.
    top: u8,
    width: u8,
    height: u8,
    /// Coverage samples row by row, two per byte, low nibble first.
    coverage: [*]const u8,

    /// Returns the coverage at column gx of row gy, from 0 to 15.
    pub fn alpha(self: Glyph, gx: usize, gy: usize) u8 {
        const sample = gy * self.width + gx;
        const byte = self.coverage[@divFloor(sample, 2)];
        return if (sample % 2 == 0) byte & 15 else byte >> 4;
    }
};

/// A glyph's metrics and where its coverage starts, as a parsed face keeps
/// them. A code without its own glyph has advance 0.
const Entry = extern struct {
    advance: u8,
    bearing: u8,
    top: u8,
    width: u8,
    height: u8,
    /// Little-endian offset of the glyph's coverage in its face's coverage,
    /// as bytes so the entry stays 7 bytes with alignment 1.
    start: [2]u8,
};

/// One face's glyphs, parsed from the embedded atlas at comptime.
const ParsedFace = struct {
    entries: [glyph_count]Entry,
    coverage: []const u8,
};

/// One face's native size and row height, in atlas pixels, and its glyphs.
const Metrics = struct {
    em: usize,
    height: usize,
    glyphs: *const ParsedFace,
};

// scripts/generate-font.py reads these four and the ASCII bounds by name.
const regular_em = 24;
const regular_height = 32;
const bold_em = 34;
const bold_height = 44;
const ascii_first = 32;
const ascii_last = 126;
const glyph_count = ascii_last - ascii_first + 1;
const font_index_bytes = @sizeOf(u16) * glyph_count;
const glyph_header_bytes = 5;

/// Body size for focus captions and absent-side notices.
pub const caption_size = 22;
/// Inline space around a caption when reserving its badge obstacle.
pub const caption_padding = 12;

const ascii = @embedFile("font-ascii.bin");
const atlas_header_bytes = @sizeOf(u16);
const regular_bytes = @as(usize, std.mem.readInt(u16, ascii[0..atlas_header_bytes], .little));
const regular_atlas = ascii[atlas_header_bytes..][0..regular_bytes];
const bold_atlas = ascii[atlas_header_bytes + regular_bytes ..];
const regular_glyphs = parseFace(regular_atlas);
const bold_glyphs = parseFace(bold_atlas);
const faces: std.EnumArray(Face, Metrics) = .init(.{
    .regular = .{ .em = regular_em, .height = regular_height, .glyphs = &regular_glyphs },
    .bold = .{ .em = bold_em, .height = bold_height, .glyphs = &bold_glyphs },
});

/// Measures a sheet label at the requested font size.
pub fn textWidth(face: Face, size: usize, label: []const u8) usize {
    var width: usize = 0;
    for (label) |c| width += advanceWidth(face, glyph(face, c), size);
    return width;
}

/// Returns how far a glyph moves the pen at the requested font size, rounded
/// to the nearest sheet pixel, so measured and drawn labels agree.
pub fn advanceWidth(face: Face, g: Glyph, size: usize) usize {
    const em = face.em();
    return geometry.divRound(@as(usize, g.advance) * size, em);
}

/// Returns the metrics and coverage of a built-in sheet glyph.
pub fn glyph(face: Face, c: u8) Glyph {
    // Preserve the existing panic diagnostic for this invariant.
    return findGlyph(face, c) orelse @panic("report label uses a glyph missing from the atlas");
}

fn findGlyph(face: Face, c: u8) ?Glyph {
    if (c < ascii_first or c > ascii_last) return null;
    const parsed = faces.get(face).glyphs;
    const entry = parsed.entries[c - ascii_first];
    if (entry.advance == 0) return null;
    return .{
        .advance = entry.advance,
        .bearing = entry.bearing,
        .top = entry.top,
        .width = entry.width,
        .height = entry.height,
        .coverage = parsed.coverage[std.mem.readInt(u16, &entry.start, .little)..].ptr,
    };
}

/// Reads one face's atlas: an offset per printable ASCII code, then each
/// glyph's five metric bytes and packed coverage. A code without its own
/// glyph points at '?'s and has none.
fn parseFace(comptime table: []const u8) ParsedFace {
    @setEvalBranchQuota(100 * table.len);
    const fallback = offsetOf(table, '?');
    var entries: [glyph_count]Entry = @splat(std.mem.zeroes(Entry));
    var coverage: [table.len]u8 = undefined;
    var len: usize = 0;
    for (&entries, ascii_first..) |*entry, c| {
        const offset = offsetOf(table, c);
        if (offset == fallback and c != '?') continue;
        const found = table[font_index_bytes + offset ..];
        const advance, const bearing, const top, const width, const height = found[0..glyph_header_bytes].*;
        const bytes = @divCeil(@as(usize, width) * height, 2);
        if (advance == 0) @compileError("an atlas glyph has no advance");
        if (found.len < glyph_header_bytes + bytes) @compileError("glyph coverage runs past the atlas");
        var start: [2]u8 = undefined;
        std.mem.writeInt(u16, &start, std.math.cast(u16, len) orelse @compileError("atlas coverage past u16 offsets"), .little);
        entry.* = .{ .advance = advance, .bearing = bearing, .top = top, .width = width, .height = height, .start = start };
        @memcpy(coverage[len..][0..bytes], found[glyph_header_bytes..][0..bytes]);
        len += bytes;
    }
    const kept = coverage[0..len].*;
    return .{ .entries = entries, .coverage = &kept };
}

/// The longest label template can print from arguments of Args. Walks the
/// template at comptime, accepting only `{d}` for an integer, `{s}` for a
/// copy word and the escapes `{{` and `}}`, so a width, fill or other
/// specifier, or a placeholder count unequal to the arguments, fails to
/// compile rather than escape the bound.
fn maxLen(comptime template: []const u8, comptime Args: type) usize {
    const types = @typeInfo(Args).@"struct".field_types;
    var len: usize = 0;
    var arg: usize = 0;
    var i: usize = 0;
    while (i < template.len) {
        const rest = template[i..];
        if (std.mem.startsWith(u8, rest, "{{") or std.mem.startsWith(u8, rest, "}}")) {
            len += 1;
            i += 2;
        } else if (std.mem.startsWith(u8, rest, "{d}") or std.mem.startsWith(u8, rest, "{s}")) {
            if (arg == types.len) @compileError("more placeholders than arguments: " ++ template);
            len += if (rest[1] == 'd') intWidth(types[arg]) else wordWidth(types[arg]);
            arg += 1;
            i += 3;
        } else if (rest[0] == '{' or rest[0] == '}') {
            @compileError("a label placeholder is {d} or {s}: " ++ template);
        } else {
            len += 1;
            i += 1;
        }
    }
    if (arg != types.len) @compileError("fewer placeholders than arguments: " ++ template);
    return len;
}

fn intWidth(comptime Field: type) usize {
    return switch (@typeInfo(Field)) {
        .int => |int| @max(digitCount(std.math.minInt(Field)), digitCount(std.math.maxInt(Field))) + @intFromBool(int.signedness == .signed),
        .comptime_int => digitCount(std.math.minInt(i128)) + 1,
        else => @compileError("{d} takes an integer"),
    };
}

fn wordWidth(comptime Field: type) usize {
    return switch (@typeInfo(Field)) {
        .pointer => copy.max_word_len,
        else => @compileError("{s} takes a copy word"),
    };
}

fn digitCount(comptime number: comptime_int) usize {
    return std.fmt.comptimePrint("{d}", .{@abs(number)}).len;
}

fn offsetOf(comptime table: []const u8, c: usize) usize {
    return std.mem.readInt(u16, table[@sizeOf(u16) * (c - ascii_first) ..][0..@sizeOf(u16)], .little);
}

test "every sheet label can be rendered by its assigned face" {
    const palette = @import("palette.zig");
    const print = std.fmt.comptimePrint;
    const digits = "0123456789";
    const regular = [_][]const u8{
        palette.Mark.changed.name(),                          palette.Mark.inserted.name(),                               palette.Mark.removed.name(), palette.Mark.revealed.name(),
        copy.not_on_side,                                     copy.before,                                                copy.after,                  digits,
        print(copy.focus_format, .{ copy.before, 123, 456 }), print(copy.scaled_focus_format, .{ copy.after, 1, 2, 50 }),
    };
    const bold = [_][]const u8{
        copy.before,                             copy.after,                      copy.moved,                                      copy.detail_section_title,                        copy.at_full_size,                                                               digits,
        print(copy.positive_shift_format, .{3}), print(copy.shift_format, .{-2}), print(copy.heading_format, .{ 1, copy.change }), print(copy.heading_format, .{ 2, copy.changes }), print(copy.moved_heading_format, .{ 1, copy.change, 1, copy.block, copy.down }), print(copy.moved_heading_format, .{ 2, copy.changes, 2, copy.blocks, copy.up }),
    };
    for (regular) |label| for (label) |c| try std.testing.expect(findGlyph(.regular, c) != null);
    for (bold) |label| for (label) |c| try std.testing.expect(findGlyph(.bold, c) != null);
    try std.testing.expectEqual(@as(?Glyph, null), findGlyph(.regular, '~'));
}

test "a label's bound counts escapes, integers at their widest and copy words" {
    // A width or fill specifier, an unknown placeholder and a placeholder
    // count unequal to the arguments are compile errors, so only accepted
    // forms are tested here.
    try std.testing.expectEqual(6 + copy.max_word_len, comptime maxLen("{{{d}}} {s}", struct { u8, []const u8 }));
    try std.testing.expectEqual(20, comptime maxLen("{d}", struct { isize }));
    try std.testing.expectEqual(4, comptime maxLen("a}}b{{", struct {}));
}

test {
    std.testing.refAllDecls(@This());
}
