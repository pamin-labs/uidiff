//! Small procedural JPEG profiles shared by the decoder gate and fuzzer.
const std = @import("std");
const cases = @import("cases.zig");

/// Encoder settings used by the pinned fixture generator.
pub const Encoding = struct {
    color: enum { ycbcr, gray, cmyk, ycck },
    vertical_samples: u8 = 1,
    progressive: bool = false,
};

/// An encoded profile and its expected SHA-256 of tightly packed RGBA8.
pub const Profile = struct {
    name: []const u8,
    file: []const u8,
    rgba_sha256: []const u8,
    encoding: Encoding,

    /// Embeds the fixture only in a consumer that reads its encoded bytes.
    pub fn encoded(comptime self: Profile) []const u8 {
        return @embedFile(subdirectory ++ "/" ++ self.file);
    }
};

// The profiles' directory beside this file, which @embedFile resolves against.
const subdirectory = "jpeg";
/// Source directory that stores the generated profiles.
pub const directory = cases.root ++ "/" ++ subdirectory;
/// The generator's frame width, in pixels.
pub const width = 37;
/// The generator's frame height, in pixels.
pub const height = 21;

/// Profiles spanning both chroma upsamplers, progressive scans and color conversions.
pub const profiles = [_]Profile{
    .{ .name = "4:2:0", .file = "420.jpg", .rgba_sha256 = "155ab91af36853d416287c39981199af21aeef97ec597a034759246b2056adeb", .encoding = .{ .color = .ycbcr, .vertical_samples = 2 } },
    .{ .name = "4:2:2", .file = "422.jpg", .rgba_sha256 = "77eda7d32955839ae96f284e2e1581432139e3aaa70f77d71edc45c7dab274d9", .encoding = .{ .color = .ycbcr } },
    .{ .name = "progressive 4:2:0", .file = "progressive.jpg", .rgba_sha256 = "155ab91af36853d416287c39981199af21aeef97ec597a034759246b2056adeb", .encoding = .{ .color = .ycbcr, .vertical_samples = 2, .progressive = true } },
    .{ .name = "grayscale", .file = "gray.jpg", .rgba_sha256 = "29c3badf86322d4fd0d0ab8cbe1d90e70f2fe22c7e6c68b7d240f72c37b4b171", .encoding = .{ .color = .gray } },
    .{ .name = "Adobe CMYK", .file = "cmyk.jpg", .rgba_sha256 = "18e094fd048780a9dbd22bc0b1ee7803deb0c93b6cac1bff90772d79451fd75c", .encoding = .{ .color = .cmyk } },
    .{ .name = "Adobe YCCK", .file = "ycck.jpg", .rgba_sha256 = "e3226da81964c5bce13197b07bcecff1eda88ffc9dbc6cd452b320703d9c2876", .encoding = .{ .color = .ycck } },
};

test {
    std.testing.refAllDecls(@This());
}
