//! Procedural screenshot canvases and painters.
const std = @import("std");
const Allocator = std.mem.Allocator;
const test_allocator = std.testing.allocator;

/// Specializes painters for an RGBA image with width, height and packed pixels.
pub fn Painters(comptime Image: type) type {
    return struct {
        const Pixel = std.meta.Elem(@FieldType(Image, "pixels"));

        /// A procedurally painted image owned by the test allocator.
        pub const Canvas = struct {
            view: Image,
            pixels: []Pixel,

            /// Rows from one `text` line's top to the next.
            pub const line_pitch = 14;

            /// Allocates a blank procedural image.
            pub fn init(width: usize, height: usize) Allocator.Error!Canvas {
                const pixels = try test_allocator.alloc(Pixel, width * height);
                @memset(pixels, white);
                return .{ .view = .{ .width = width, .height = height, .pixels = pixels }, .pixels = pixels };
            }

            /// Releases the pixel buffer.
            pub fn deinit(self: *Canvas) void {
                test_allocator.free(self.pixels);
                self.* = undefined;
            }

            /// Allocates the default square used by small tests.
            pub fn square() Allocator.Error!Canvas {
                return init(64, 64);
            }

            /// Borrows a writable row of painted pixels.
            pub fn row(self: Canvas, y: usize) []Pixel {
                return self.pixels[y * self.view.width ..][0..self.view.width];
            }

            /// Copies a source interval into this image.
            pub fn copyRows(self: Canvas, target_y: usize, source: Canvas, first: usize, end: usize) void {
                const width = self.view.width;
                @memcpy(self.pixels[target_y * width ..][0 .. (end - first) * width], source.pixels[first * width .. end * width]);
            }

            /// Copies part of each row into the corresponding destination columns.
            pub fn copyColumns(self: Canvas, target_y: usize, source: Canvas, first: usize, end: usize, left: usize, right: usize) void {
                for (first..end, target_y..) |source_y, row_y| @memcpy(self.row(row_y)[left..right], source.row(source_y)[left..right]);
            }

            /// Paints repeated lines with distinct procedural strokes.
            pub fn text(self: Canvas, left: usize, right: usize, first: usize, seed: usize, ink: u8) void {
                var y = first;
                var row_seed = seed;
                while (y + 9 <= self.view.height) : ({
                    y += line_pitch;
                    row_seed += 1;
                }) {
                    self.line(left, right, y, row_seed, ink);
                }
            }

            /// Paints one line of procedural text.
            pub fn line(self: Canvas, left: usize, right: usize, y: usize, seed: usize, ink: u8) void {
                var x = left + seed * 5 % 7;
                var glyph: usize = 0;
                while (x + 8 < right) : ({
                    x += 9;
                    glyph += 1;
                }) {
                    if ((seed + glyph) % 6 == 5) continue;
                    const shape = seed * 3 + glyph * 7 + @divFloor(seed, 3);
                    const stem = 1 + shape % 4;
                    for (0..9) |stroke_y| {
                        self.row(y + stroke_y)[x + stem - 1 ..][0..4].* =
                            .{ inkShade(ink, 1), inkShade(ink, 4), inkShade(ink, 4), inkShade(ink, 2) };
                    }
                    self.fill(x, y + shape % 7, 6, 1, inkShade(ink, 4));
                }
            }

            /// Replaces the red channel in a rectangle.
            pub fn red(self: Canvas, x: usize, y: usize, width: usize, height: usize, value: u8) void {
                for (y..y + height) |row_y| for (self.row(row_y)[x..][0..width]) |*pixel| {
                    pixel[0] = value;
                };
            }

            /// Paints the default small changed block.
            pub fn block(self: Canvas, x: usize, y: usize) void {
                self.red(x, y, block_size, block_size, 0);
            }

            /// Fills a rectangle with a single RGBA color.
            pub fn fill(self: Canvas, x: usize, y: usize, width: usize, height: usize, color: Pixel) void {
                for (y..y + height) |row_y| @memset(self.row(row_y)[x..][0..width], color);
            }

            /// Allocates a copy with added rows.
            pub fn insert(self: Canvas, y: usize, count: usize, growth: usize) Allocator.Error!Canvas {
                const after = try init(self.view.width, self.view.height + growth);
                after.copyRows(0, self, 0, y);
                after.copyRows(y + count, self, y, after.view.height - count);
                return after;
            }
        };

        /// A blank pair for exchanging adjacent rows with independent source pixels.
        pub const RowExchange = struct {
            before: Canvas,
            after: Canvas,

            /// First of the two row bands.
            pub const upper = 40;
            /// Height and displacement of the exchanged bands.
            pub const pitch = 40;

            /// Allocates both canvases at the same size.
            pub fn init() Allocator.Error!RowExchange {
                var before = try Canvas.init(256, 160);
                errdefer before.deinit();
                return .{ .before = before, .after = try Canvas.init(before.view.width, before.view.height) };
            }

            /// Releases both canvases.
            pub fn deinit(self: *RowExchange) void {
                self.before.deinit();
                self.after.deinit();
                self.* = undefined;
            }

            /// Copies the two source bands to swapped positions.
            pub fn exchange(self: RowExchange) void {
                self.after.copyRows(upper, self.before, upper + pitch, upper + pitch * 2);
                self.after.copyRows(upper + pitch, self.before, upper, upper + pitch);
            }
        };

        /// What insertBanner varies: the panel's width and the inserted rows'
        /// backdrop.
        pub const Banner = struct {
            width: usize = 200,
            backdrop: Pixel = white,
        };

        /// Opaque white for blank screenshot fixtures.
        pub const white: Pixel = @splat(255);
        /// Side length of the small block used by comparison fixtures.
        pub const block_size = 2;

        /// Computes a coverage sample over white paper.
        pub fn inkShade(ink: u8, coverage: u16) Pixel {
            const tone: u8 = @intCast(255 - @divFloor(@as(u16, 255 - ink) * coverage, 4));
            return .{ tone, tone, tone, 255 };
        }

        /// Paints an antialiased diagonal at the given horizontal offset.
        pub fn diagonal(shift: usize) Allocator.Error!Canvas {
            const page = try Canvas.square();
            const samples = 8;
            for (0..page.view.height) |y| {
                for (page.row(y), 0..) |*pixel, x| {
                    var covered: usize = 0;
                    for (0..samples) |sy| {
                        for (0..samples) |sx| {
                            // Distance in units of 1/(4*samples).
                            const distance = (int(x) - 8 - int(shift)) * 4 * samples +
                                2 * (2 * int(sx) + 1) - int(y) * 2 * samples - (2 * int(sy) + 1);
                            if (@abs(distance) < 6 * samples) covered += 1;
                        }
                    }
                    // Rounded to nearest as value.divRound does; this leaf module
                    // imports nothing, so it cannot call it.
                    const gray: u8 = @intCast(@divFloor(255 * (samples * samples - covered) + @divFloor(samples * samples, 2), samples * samples));
                    pixel.* = .{ gray, gray, gray, 255 };
                }
            }
            return page;
        }

        /// Paints distinct repeating bands in the selected columns.
        pub fn paintBands(page: Canvas, x: usize, width: usize) void {
            var top: usize = 0;
            while (top + 7 <= page.view.height) : (top += 7) {
                const band = @divFloor(top, 7);
                page.red(x + ((band * 7) % (width - 6)), top, 6, 5, @intCast(band % 200));
            }
        }

        /// Draws adjacent cards with independent label and value edits. The caller owns both canvases.
        pub fn compactCardEdits() Allocator.Error![2]Canvas {
            var before = try Canvas.init(480, 164);
            errdefer before.deinit();
            const after = try Canvas.init(480, 164);
            for ([_]Canvas{ before, after }) |page| {
                for ([_]usize{ 20, 254 }) |left| {
                    page.fill(left, 20, 198, 112, inkShade(120, 4));
                    page.fill(left + 2, 22, 194, 108, inkShade(240, 4));
                }
            }
            for ([_]usize{ 52, 286 }) |left| {
                before.fill(left, 44, 40, 12, inkShade(64, 4));
                after.fill(left, 44, 56, 12, inkShade(72, 4));
                before.fill(left, 70, 68, 22, inkShade(64, 4));
                after.fill(left, 70, 82, 22, inkShade(72, 4));
            }
            return .{ before, after };
        }

        /// Paints the edge and label of a single card.
        pub fn paintCard(page: Canvas, x: usize, y: usize, width: usize, height: usize, seed: usize) void {
            const edge: Pixel = .{ 180, 183, 189, 255 };
            const visible = @min(height, page.view.height - y);
            page.fill(x, y, width, 1, edge);
            if (visible == height) page.fill(x, y + height - 1, width, 1, edge);
            page.fill(x, y, 1, visible, edge);
            page.fill(x + width - 1, y, 1, visible, edge);
            if (visible >= 17) page.line(x + 12, x + 86, y + 8, seed, 40);
        }

        /// Paints fixed page chrome across the full width: a header at the top
        /// and a footer of `footer_height` rows at the bottom holding one
        /// button whose left edge is `button_x`. The button starts 10 rows
        /// into the footer and is clamped to the footer's remaining rows.
        /// Asserts the footer has at least 10 rows.
        pub fn fixedChrome(page: Canvas, footer_height: usize, button_x: usize) void {
            const width = page.view.width;
            const footer_y = page.view.height - footer_height;
            page.fill(0, 0, width, 41, .{ 220, 220, 235, 255 });
            page.fill(0, footer_y, width, footer_height, .{ 235, 225, 220, 255 });
            page.fill(button_x, footer_y + 10, 61, @min(21, footer_height - 10), .{ 50, 50, 200, 255 });
        }

        /// Copies page with `rows` rows of `banner.backdrop` inserted at row
        /// `y`, growing it by `growth`, and paints a panel `banner.width` wide
        /// across them from 4 rows in, 10 rows shorter than the insertion.
        /// Asserts `rows` is at least 10.
        pub fn insertBanner(page: Canvas, y: usize, rows: usize, growth: usize, banner: Banner) Allocator.Error!Canvas {
            const after = try page.insert(y, rows, growth);
            after.fill(0, y, after.view.width, rows, banner.backdrop);
            after.fill(10, y + 4, banner.width, rows - 10, .{ 200, 220, 240, 255 });
            return after;
        }

        /// Paints one pixel per row key in a one-column image, so its rows
        /// differ exactly where the keys do, for an alignment sample beside
        /// hand-written keys. Asserts each key fits the red channel.
        pub fn keyRows(row_keys: []const u64) Allocator.Error!Canvas {
            const page = try Canvas.init(1, row_keys.len);
            for (page.pixels, row_keys) |*pixel, key| pixel.* = .{ @intCast(key), 0, 0, 255 };
            return page;
        }

        fn int(n: usize) isize {
            return @intCast(n);
        }
    };
}
