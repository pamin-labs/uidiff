//! Bitmap glyphs, typographic metrics, and formatted sheet labels.
const std = @import("std");
const copy = @import("copy.zig");

/// An embedded glyph atlas and its metrics.
pub const Face = enum {
    regular,
    bold,

    /// Returns the row height for the requested font size.
    pub fn height(self: Face, size: usize) usize {
        return ((if (self == .bold) @as(usize, bold_height) else regular_height) * size + self.em() - 1) / self.em();
    }

    /// The rasterized font's native size.
    pub fn em(self: Face) usize {
        return if (self == .bold) bold_em else regular_em;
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
        const byte = self.coverage[sample / 2];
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

/// Measures a sheet label at the requested font size.
pub fn textWidth(face: Face, size: usize, label: []const u8) usize {
    const em = face.em();
    var width: usize = 0;
    for (label) |c| width += (@as(usize, glyph(face, c).advance) * size + em / 2) / em;
    return width;
}

/// Returns the metrics and coverage of a built-in sheet glyph.
pub fn glyph(face: Face, c: u8) Glyph {
    // Preserve the existing panic diagnostic for this invariant.
    return findGlyph(face, c) orelse @panic("report label uses a glyph missing from the atlas");
}

fn findGlyph(face: Face, c: u8) ?Glyph {
    if (c < ascii_first or c > ascii_last) return null;
    const parsed = if (face == .bold) &bold_glyphs else &regular_glyphs;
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
        const bytes = (@as(usize, width) * height + 1) / 2;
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

/// The longest label template can print from arguments of Args, whose
/// placeholders are all `{d}` or `{s}`.
fn maxLen(comptime template: []const u8, comptime Args: type) usize {
    const types = @typeInfo(Args).@"struct".field_types;
    var len = template.len - 3 * types.len;
    for (types) |Field| len += switch (@typeInfo(Field)) {
        .int => |int| @max(digitCount(std.math.minInt(Field)), digitCount(std.math.maxInt(Field))) + @intFromBool(int.signedness == .signed),
        .comptime_int => digitCount(std.math.minInt(i128)) + 1,
        .pointer => copy.max_word_len,
        else => @compileError("a label argument is an integer or a copy word"),
    };
    return len;
}

fn digitCount(comptime number: comptime_int) usize {
    return std.fmt.comptimePrint("{d}", .{@abs(number)}).len;
}

fn offsetOf(comptime table: []const u8, c: usize) usize {
    return std.mem.readInt(u16, table[@sizeOf(u16) * (c - ascii_first) ..][0..@sizeOf(u16)], .little);
}

test "every sheet label can be rendered by its assigned face" {
    const palette = @import("palette.zig");
    const fg = std.fmt.comptimePrint;
    const digits = "0123456789";
    const regular = [_][]const u8{
        palette.Mark.changed.name(),                       palette.Mark.inserted.name(),                            palette.Mark.removed.name(), palette.Mark.revealed.name(),
        copy.not_on_side,                                  copy.before,                                             copy.after,                  digits,
        fg(copy.focus_format, .{ copy.before, 123, 456 }), fg(copy.scaled_focus_format, .{ copy.after, 1, 2, 50 }),
    };
    const bold = [_][]const u8{
        copy.before,                          copy.after,                   copy.moved,                                   copy.detail_section_title,                     copy.at_full_size,                                                            digits,
        fg(copy.positive_shift_format, .{3}), fg(copy.shift_format, .{-2}), fg(copy.heading_format, .{ 1, copy.change }), fg(copy.heading_format, .{ 2, copy.changes }), fg(copy.moved_heading_format, .{ 1, copy.change, 1, copy.block, copy.down }), fg(copy.moved_heading_format, .{ 2, copy.changes, 2, copy.blocks, copy.up }),
    };
    for (regular) |label| for (label) |c| try std.testing.expect(findGlyph(.regular, c) != null);
    for (bold) |label| for (label) |c| try std.testing.expect(findGlyph(.bold, c) != null);
    try std.testing.expectEqual(@as(?Glyph, null), findGlyph(.regular, '~'));
}

test {
    std.testing.refAllDecls(@This());
}
