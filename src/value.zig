//! Shared data types and image bounds.
const std = @import("std");
const image = @import("value/image.zig");
const unfilled = @import("value/unfilled.zig");
const geometry = @import("value/geometry.zig");
const findings = @import("value/findings.zig");
const scale = @import("value/scale.zig");
const rounding = @import("value/rounding.zig");

/// Borrowed packed pixels and their source dimensions.
pub const Image = image.Image;
/// Borrowed images in comparison order.
pub const Pair = image.Pair;
/// Four channels in RGBA byte order.
pub const Pixel = image.Pixel;
/// The native vector width in packed RGBA8 pixels.
pub const pixel_lanes = image.pixel_lanes;
/// Packs a lane mask into an integer whose bit i is lane i.
pub const laneBits = image.laneBits;
/// Compares all four channels of two pixels at once.
pub const samePixel = image.samePixel;
/// Compares packed RGBA runs without reading past either slice.
pub const sameRun = image.sameRun;
/// Reports whether every pixel of a run repeats its first.
pub const uniformRun = image.uniformRun;
/// Finds the index nearest the first or last pixel where two runs differ.
pub const findDiff = image.findDiff;
/// Compares one vector step of packed pixels, already loaded, with another step's pixels.
pub const sameLanes = image.sameLanes;
/// Loads one vector step of packed pixels as 32-bit words.
pub const loadLanes = image.loadLanes;
/// Reports, per lane, whether one vector step of loaded pixels, or the AND of two loaded steps, has full alpha coverage.
pub const opaqueLanes = image.opaqueLanes;
/// Reports whether a pixel has full alpha coverage.
pub const isOpaquePixel = image.isOpaquePixel;
/// Reports whether both pixels have full alpha coverage.
pub const bothOpaque = image.bothOpaque;
/// Dimensions in whole pixels: a source image's in device pixels, a
/// rendered sheet's in sheet pixels.
pub const Size = geometry.Size;
/// Rectangle in device pixels.
pub const Box = geometry.Box;
/// Whole-pixel rectangle in device coordinates.
pub const PixelRect = geometry.PixelRect;
/// Accumulates the rectangle enclosing whole-pixel runs.
pub const PixelBounds = geometry.PixelBounds;
/// Whole-pixel rectangle in the rendered sheet.
pub const SheetRect = geometry.SheetRect;
/// Device pixels per CSS pixel.
pub const Scale = scale.Scale;
/// CSS-pixel length.
pub const CssPx = scale.CssPx;
/// Source dimensions per side.
pub const Sizes = geometry.Sizes;
/// The most regions a comparison reports and a sheet accepts.
pub const max_regions = findings.max_regions;
/// Rows in the rendered sheet's coordinate space.
pub const SheetRowRange = geometry.SheetRowRange;
/// Columns in the rendered sheet's coordinate space.
pub const SheetColumnRange = geometry.SheetColumnRange;
/// The sides affected by a change.
pub const Kind = findings.Kind;
/// A numbered change with boxes on the affected sides.
pub const Region = findings.Region;
/// Returns the side that holds a one-sided kind's only box.
pub const soleSide = findings.soleSide;
/// Selects the source image for a region or annotation.
pub const Side = geometry.Side;
/// The left or right flank of an outline or a pane.
pub const Flank = geometry.Flank;
/// Which end of an extent along an axis: its first index or its last.
pub const ExtentEnd = geometry.ExtentEnd;
/// The index a search or probe moves along: a column or a row.
pub const Axis = geometry.Axis;
/// One column range in device pixels.
pub const ColumnRange = geometry.ColumnRange;
/// One aligned row range in device pixels.
pub const RowRange = geometry.RowRange;
/// A block aligned at different vertical positions, within the given columns.
pub const Move = findings.Move;
/// Content a scroll brought into view on the after image.
pub const Revealed = findings.Revealed;
/// Borrows a comparison's regions, moves and revealed content.
pub const Findings = findings.Findings;
/// The most pixels one image may hold.
pub const max_pixels = geometry.max_pixels;
/// Arithmetic bound for a single dimension.
pub const max_extent = geometry.max_extent;
/// The largest encoded input file or byte stream accepted, in bytes.
pub const max_encoded_bytes = image.max_encoded_bytes;
/// The most memory one decode may hold, in bytes.
pub const max_decode_bytes = image.max_decode_bytes;

/// Converts a CSS distance to whole device pixels, at most a longest side.
pub const wholeDevice = scale.wholeDevice;
/// Returns the signed displacement from a before row to an after row.
pub const displacement = geometry.displacement;
/// Returns the absolute distance between two rows, or between two row counts.
pub const shift = geometry.shift;
/// Returns the combined canvas of two sizes: the larger width and height.
pub const canvasSize = geometry.canvasSize;
/// Reports whether two half-open extents share an index.
pub const extentsOverlap = geometry.extentsOverlap;
/// Returns the indices two half-open extents share, or null when none.
pub const extentsIntersect = geometry.extentsIntersect;
/// Returns how far two boxes overlap along an axis; negative across a gap.
pub const overlapAlong = geometry.overlapAlong;
/// Expands a whole-pixel rectangle by separate column and row amounts.
pub const outsetAxes = geometry.outsetAxes;
/// Returns the same borrowed images with their sides exchanged.
pub const reversePair = image.reversePair;
/// Divides rounding to the nearest integer, a half up; vectors lane by lane.
pub const divRound = rounding.divRound;

/// Allocates storage that its owner will fully initialize.
pub const allocUnfilled = unfilled.allocUnfilled;
/// Releases storage obtained from allocUnfilled.
pub const freeUnfilled = unfilled.freeUnfilled;
/// Grows allocUnfilled storage without keeping its contents.
pub const reserveUnfilled = unfilled.reserveUnfilled;

test {
    std.testing.refAllDecls(image);
    std.testing.refAllDecls(unfilled);
    std.testing.refAllDecls(geometry);
    std.testing.refAllDecls(findings);
    std.testing.refAllDecls(scale);
    std.testing.refAllDecls(rounding);
}

test {
    std.testing.refAllDecls(@This());
}
