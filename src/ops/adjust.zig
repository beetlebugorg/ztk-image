//! The sample operations: grayscale and invert. Grayscale computes the
//! luma of ITU-R BT.601 from the stored sRGB values, with no conversion
//! to linear light. The weights are 77, 150, and 29, and they sum to 256.
//! A gray source is copied. Invert replaces each color sample with 255
//! minus the sample. Alpha stays in both operations. The reads use
//! `image.row`, so a source stride larger than a row works.
// SPDX-License-Identifier: MIT

const std = @import("std");
const core = @import("../core/core.zig");
const Image = @import("../core/image.zig").Image;

/// Gives `gray8` from `gray8` or `rgb8`, and `gray_alpha8` from
/// `gray_alpha8` or `rgba8`.
pub fn grayscale(gpa: std.mem.Allocator, image: Image, limits: core.Limits) core.Error!Image {
    const out_format: core.PixelFormat = switch (image.format) {
        .gray8, .rgb8 => .gray8,
        .gray_alpha8, .rgba8 => .gray_alpha8,
    };
    var out = try Image.init(gpa, image.width, image.height, out_format, limits);
    errdefer out.deinit(gpa);

    const w = @as(usize, image.width);
    for (0..@as(usize, image.height)) |y| {
        const src = image.row(@intCast(y));
        const dst = out.row(@intCast(y));
        switch (image.format) {
            .gray8, .gray_alpha8 => @memcpy(dst, src),
            .rgb8 => for (0..w) |x| {
                const p = src[x * 3 ..][0..3];
                const lum = (77 * @as(u32, p[0]) + 150 * @as(u32, p[1]) +
                    29 * @as(u32, p[2]) + 128) >> 8;
                dst[x] = @intCast(lum);
            },
            .rgba8 => for (0..w) |x| {
                const p = src[x * 4 ..][0..4];
                const lum = (77 * @as(u32, p[0]) + 150 * @as(u32, p[1]) +
                    29 * @as(u32, p[2]) + 128) >> 8;
                dst[x * 2] = @intCast(lum);
                dst[x * 2 + 1] = p[3];
            },
        }
    }
    return out;
}

/// Gives `255 - v` for each color sample. Alpha stays.
pub fn invert(gpa: std.mem.Allocator, image: Image, limits: core.Limits) core.Error!Image {
    var out = try Image.init(gpa, image.width, image.height, image.format, limits);
    errdefer out.deinit(gpa);

    const w = @as(usize, image.width);
    for (0..@as(usize, image.height)) |y| {
        const src = image.row(@intCast(y));
        const dst = out.row(@intCast(y));
        switch (image.format) {
            .gray8 => for (0..w) |x| {
                dst[x] = 255 - src[x];
            },
            .gray_alpha8 => for (0..w) |x| {
                dst[x * 2] = 255 - src[x * 2];
                dst[x * 2 + 1] = src[x * 2 + 1];
            },
            .rgb8 => for (0..w) |x| {
                dst[x * 3] = 255 - src[x * 3];
                dst[x * 3 + 1] = 255 - src[x * 3 + 1];
                dst[x * 3 + 2] = 255 - src[x * 3 + 2];
            },
            .rgba8 => for (0..w) |x| {
                dst[x * 4] = 255 - src[x * 4];
                dst[x * 4 + 1] = 255 - src[x * 4 + 1];
                dst[x * 4 + 2] = 255 - src[x * 4 + 2];
                dst[x * 4 + 3] = src[x * 4 + 3];
            },
        }
    }
    return out;
}

fn makeImage(gpa: std.mem.Allocator, width: u32, height: u32, format: core.PixelFormat, data: []const u8) !Image {
    var image = try Image.init(gpa, width, height, format, .{});
    errdefer image.deinit(gpa);
    const row_bytes = @as(usize, width) * format.bytes();
    for (0..@as(usize, height)) |y| {
        @memcpy(image.row(@intCast(y)), data[y * row_bytes ..][0..row_bytes]);
    }
    return image;
}

fn expectImage(image: Image, width: u32, height: u32, format: core.PixelFormat, expected: []const u8) !void {
    try std.testing.expectEqual(width, image.width);
    try std.testing.expectEqual(height, image.height);
    try std.testing.expectEqual(format, image.format);
    try std.testing.expectEqualSlices(u8, expected, image.pixels);
}

fn expectSame(expected: Image, actual: Image) !void {
    try std.testing.expectEqual(expected.width, actual.width);
    try std.testing.expectEqual(expected.height, actual.height);
    try std.testing.expectEqual(expected.format, actual.format);
    try std.testing.expectEqual(expected.stride, actual.stride);
    try std.testing.expectEqualSlices(u8, expected.pixels, actual.pixels);
}

test "adjust: grayscale of rgb8" {
    const gpa = std.testing.allocator;
    const data = [_]u8{
        255, 255, 255,
        255, 0,   0,
        0,   255, 0,
        0,   0,   255,
        0,   0,   0,
    };
    var src = try makeImage(gpa, 5, 1, .rgb8, &data);
    defer src.deinit(gpa);
    const before = try gpa.dupe(u8, src.pixels);
    defer gpa.free(before);

    var out = try grayscale(gpa, src, .{});
    defer out.deinit(gpa);
    try expectImage(out, 5, 1, .gray8, &.{ 255, 77, 149, 29, 0 });
    try std.testing.expectEqualSlices(u8, before, src.pixels);
}

test "adjust: grayscale keeps alpha and copies gray" {
    const gpa = std.testing.allocator;
    const rgba = [_]u8{ 255, 0, 0, 9 };
    var src = try makeImage(gpa, 1, 1, .rgba8, &rgba);
    defer src.deinit(gpa);
    var out = try grayscale(gpa, src, .{});
    defer out.deinit(gpa);
    try expectImage(out, 1, 1, .gray_alpha8, &.{ 77, 9 });

    const gray = [_]u8{ 1, 2, 3, 4, 5, 6 };
    var g = try makeImage(gpa, 3, 2, .gray8, &gray);
    defer g.deinit(gpa);
    var g_out = try grayscale(gpa, g, .{});
    defer g_out.deinit(gpa);
    try expectSame(g, g_out);

    const ga = [_]u8{ 10, 20, 30, 40 };
    var ga_src = try makeImage(gpa, 2, 1, .gray_alpha8, &ga);
    defer ga_src.deinit(gpa);
    var ga_out = try grayscale(gpa, ga_src, .{});
    defer ga_out.deinit(gpa);
    try expectSame(ga_src, ga_out);
}

test "adjust: invert changes color samples and keeps alpha" {
    const gpa = std.testing.allocator;
    const rgba = [_]u8{ 0, 100, 255, 7 };
    var src = try makeImage(gpa, 1, 1, .rgba8, &rgba);
    defer src.deinit(gpa);
    const before = try gpa.dupe(u8, src.pixels);
    defer gpa.free(before);

    var out = try invert(gpa, src, .{});
    defer out.deinit(gpa);
    try expectImage(out, 1, 1, .rgba8, &.{ 255, 155, 0, 7 });
    try std.testing.expectEqualSlices(u8, before, src.pixels);

    var twice = try invert(gpa, out, .{});
    defer twice.deinit(gpa);
    try expectSame(src, twice);

    const ga = [_]u8{ 10, 20 };
    var ga_src = try makeImage(gpa, 1, 1, .gray_alpha8, &ga);
    defer ga_src.deinit(gpa);
    var ga_out = try invert(gpa, ga_src, .{});
    defer ga_out.deinit(gpa);
    try expectImage(ga_out, 1, 1, .gray_alpha8, &.{ 245, 20 });

    const gray = [_]u8{ 0, 128, 255 };
    var g = try makeImage(gpa, 3, 1, .gray8, &gray);
    defer g.deinit(gpa);
    var g_out = try invert(gpa, g, .{});
    defer g_out.deinit(gpa);
    try expectImage(g_out, 3, 1, .gray8, &.{ 255, 127, 0 });
}

fn paddedSource(gpa: std.mem.Allocator, data: []const u8) !Image {
    const pixels = try gpa.alloc(u8, 16);
    @memset(pixels, 0xEE);
    @memcpy(pixels[0..6], data[0..6]);
    @memcpy(pixels[8..14], data[6..12]);
    return .{ .width = 2, .height = 2, .format = .rgb8, .stride = 8, .pixels = pixels };
}

test "adjust: a source stride larger than a row" {
    const gpa = std.testing.allocator;
    const data = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
    var packed_img = try makeImage(gpa, 2, 2, .rgb8, &data);
    defer packed_img.deinit(gpa);
    var padded = try paddedSource(gpa, &data);
    defer padded.deinit(gpa);
    const before = try gpa.dupe(u8, padded.pixels);
    defer gpa.free(before);

    var gray_p = try grayscale(gpa, packed_img, .{});
    defer gray_p.deinit(gpa);
    var gray_s = try grayscale(gpa, padded, .{});
    defer gray_s.deinit(gpa);
    try expectSame(gray_p, gray_s);

    var inv_p = try invert(gpa, packed_img, .{});
    defer inv_p.deinit(gpa);
    var inv_s = try invert(gpa, padded, .{});
    defer inv_s.deinit(gpa);
    try expectSame(inv_p, inv_s);

    try std.testing.expectEqualSlices(u8, before, padded.pixels);
}
