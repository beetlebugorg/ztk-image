//! The geometric operations: crop, flip, flop, and rotate. Each function
//! reads the source image and writes a new image. Crop and flip copy
//! whole rows with `@memcpy`. Flop and rotate copy one pixel at a time.
//! The reads use `image.row`, so a source stride larger than a row works.
//! The source bytes do not change.
// SPDX-License-Identifier: MIT

const std = @import("std");
const core = @import("../core/core.zig");
const Image = @import("../core/image.zig").Image;

/// A rectangle of pixels. `x` and `y` can be negative.
pub const Rect = struct { x: i64, y: i64, width: u32, height: u32 };

/// Copies the part of the image inside `rect`. The rectangle is clipped
/// to the image first.
pub fn crop(gpa: std.mem.Allocator, image: Image, rect: Rect, limits: core.Limits) core.Error!Image {
    if (rect.width == 0 or rect.height == 0) return error.Corrupt;
    const w = @as(i64, image.width);
    const h = @as(i64, image.height);
    const x0 = @max(rect.x, 0);
    const y0 = @max(rect.y, 0);
    if (x0 >= w or y0 >= h) return error.Corrupt;
    const x1 = @min(rect.x +| @as(i64, rect.width), w);
    const y1 = @min(rect.y +| @as(i64, rect.height), h);
    if (x1 <= x0 or y1 <= y0) return error.Corrupt;
    const out_w: u32 = @intCast(x1 - x0);
    const out_h: u32 = @intCast(y1 - y0);

    var out = try Image.init(gpa, out_w, out_h, image.format, limits);
    errdefer out.deinit(gpa);

    const bpp = image.format.bytes();
    const row_bytes = @as(usize, out_w) * bpp;
    const src_x = @as(usize, @intCast(x0)) * bpp;
    const src_y = @as(usize, @intCast(y0));
    for (0..@as(usize, out_h)) |dy| {
        const src = image.row(@intCast(src_y + dy));
        @memcpy(out.row(@intCast(dy)), src[src_x..][0..row_bytes]);
    }
    return out;
}

/// Mirrors the rows: the top row becomes the bottom row.
pub fn flip(gpa: std.mem.Allocator, image: Image, limits: core.Limits) core.Error!Image {
    var out = try Image.init(gpa, image.width, image.height, image.format, limits);
    errdefer out.deinit(gpa);

    const h = @as(usize, image.height);
    for (0..h) |y| {
        @memcpy(out.row(@intCast(y)), image.row(@intCast(h - 1 - y)));
    }
    return out;
}

/// Mirrors the columns: the left column becomes the right column.
pub fn flop(gpa: std.mem.Allocator, image: Image, limits: core.Limits) core.Error!Image {
    var out = try Image.init(gpa, image.width, image.height, image.format, limits);
    errdefer out.deinit(gpa);

    const w = @as(usize, image.width);
    const bpp = image.format.bytes();
    for (0..@as(usize, image.height)) |y| {
        const src = image.row(@intCast(y));
        const dst = out.row(@intCast(y));
        for (0..w) |x| {
            @memcpy(dst[(w - 1 - x) * bpp ..][0..bpp], src[x * bpp ..][0..bpp]);
        }
    }
    return out;
}

/// The direction of `rotate`. Each value is a clockwise turn.
pub const Turn = enum { cw90, cw180, cw270 };

/// Turns the image clockwise by 90, 180, or 270 degrees.
pub fn rotate(gpa: std.mem.Allocator, image: Image, turn: Turn, limits: core.Limits) core.Error!Image {
    const w = @as(usize, image.width);
    const h = @as(usize, image.height);
    const out_w = if (turn == .cw180) w else h;
    const out_h = if (turn == .cw180) h else w;

    var out = try Image.init(gpa, @intCast(out_w), @intCast(out_h), image.format, limits);
    errdefer out.deinit(gpa);

    const bpp = image.format.bytes();
    for (0..out_h) |y| {
        const dst = out.row(@intCast(y));
        for (0..out_w) |x| {
            const sx = switch (turn) {
                .cw90 => y,
                .cw180 => w - 1 - x,
                .cw270 => w - 1 - y,
            };
            const sy = switch (turn) {
                .cw90 => h - 1 - x,
                .cw180 => h - 1 - y,
                .cw270 => x,
            };
            const src = image.row(@intCast(sy));
            @memcpy(dst[x * bpp ..][0..bpp], src[sx * bpp ..][0..bpp]);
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

fn graySource(gpa: std.mem.Allocator) !Image {
    return makeImage(gpa, 3, 2, .gray8, &.{ 1, 2, 3, 4, 5, 6 });
}

test "transform: flip and flop" {
    const gpa = std.testing.allocator;
    var src = try graySource(gpa);
    defer src.deinit(gpa);
    const before = try gpa.dupe(u8, src.pixels);
    defer gpa.free(before);

    var f = try flip(gpa, src, .{});
    defer f.deinit(gpa);
    try expectImage(f, 3, 2, .gray8, &.{ 4, 5, 6, 1, 2, 3 });

    var m = try flop(gpa, src, .{});
    defer m.deinit(gpa);
    try expectImage(m, 3, 2, .gray8, &.{ 3, 2, 1, 6, 5, 4 });

    try std.testing.expectEqualSlices(u8, before, src.pixels);
}

test "transform: repeated turns and flips give the source" {
    const gpa = std.testing.allocator;
    var src = try graySource(gpa);
    defer src.deinit(gpa);

    var a = try rotate(gpa, src, .cw90, .{});
    defer a.deinit(gpa);
    var b = try rotate(gpa, a, .cw90, .{});
    defer b.deinit(gpa);
    var c = try rotate(gpa, b, .cw90, .{});
    defer c.deinit(gpa);
    var d = try rotate(gpa, c, .cw90, .{});
    defer d.deinit(gpa);
    try expectSame(src, d);

    var e = try rotate(gpa, a, .cw270, .{});
    defer e.deinit(gpa);
    try expectSame(src, e);

    var f = try flip(gpa, src, .{});
    defer f.deinit(gpa);
    var g = try flip(gpa, f, .{});
    defer g.deinit(gpa);
    try expectSame(src, g);
}

test "transform: rgba8 pixels move as a whole" {
    const gpa = std.testing.allocator;
    const data = [_]u8{
        1,  2,  3,  4,  5,  6,  7,  8,  9,  10, 11, 12,
        13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24,
    };
    var src = try makeImage(gpa, 3, 2, .rgba8, &data);
    defer src.deinit(gpa);

    var f = try flip(gpa, src, .{});
    defer f.deinit(gpa);
    try expectImage(f, 3, 2, .rgba8, &.{
        13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24,
        1,  2,  3,  4,  5,  6,  7,  8,  9,  10, 11, 12,
    });

    var m = try flop(gpa, src, .{});
    defer m.deinit(gpa);
    try expectImage(m, 3, 2, .rgba8, &.{
        9,  10, 11, 12, 5,  6,  7,  8,  1,  2,  3,  4,
        21, 22, 23, 24, 17, 18, 19, 20, 13, 14, 15, 16,
    });

    var a = try rotate(gpa, src, .cw90, .{});
    defer a.deinit(gpa);
    try expectImage(a, 2, 3, .rgba8, &.{
        13, 14, 15, 16, 1, 2,  3,  4,
        17, 18, 19, 20, 5, 6,  7,  8,
        21, 22, 23, 24, 9, 10, 11, 12,
    });

    var b = try rotate(gpa, src, .cw180, .{});
    defer b.deinit(gpa);
    try expectImage(b, 3, 2, .rgba8, &.{
        21, 22, 23, 24, 17, 18, 19, 20, 13, 14, 15, 16,
        9,  10, 11, 12, 5,  6,  7,  8,  1,  2,  3,  4,
    });

    var c = try rotate(gpa, src, .cw270, .{});
    defer c.deinit(gpa);
    try expectImage(c, 2, 3, .rgba8, &.{
        9, 10, 11, 12, 21, 22, 23, 24,
        5, 6,  7,  8,  17, 18, 19, 20,
        1, 2,  3,  4,  13, 14, 15, 16,
    });
}

test "transform: rotate turns" {
    const gpa = std.testing.allocator;
    var src = try graySource(gpa);
    defer src.deinit(gpa);
    const before = try gpa.dupe(u8, src.pixels);
    defer gpa.free(before);

    var a = try rotate(gpa, src, .cw90, .{});
    defer a.deinit(gpa);
    try expectImage(a, 2, 3, .gray8, &.{ 4, 1, 5, 2, 6, 3 });

    var b = try rotate(gpa, src, .cw180, .{});
    defer b.deinit(gpa);
    try expectImage(b, 3, 2, .gray8, &.{ 6, 5, 4, 3, 2, 1 });

    var c = try rotate(gpa, src, .cw270, .{});
    defer c.deinit(gpa);
    try expectImage(c, 2, 3, .gray8, &.{ 3, 6, 2, 5, 1, 4 });

    try std.testing.expectEqualSlices(u8, before, src.pixels);
}

test "transform: crop clips the rectangle" {
    const gpa = std.testing.allocator;
    var src = try graySource(gpa);
    defer src.deinit(gpa);
    const before = try gpa.dupe(u8, src.pixels);
    defer gpa.free(before);

    var a = try crop(gpa, src, .{ .x = 1, .y = 0, .width = 2, .height = 2 }, .{});
    defer a.deinit(gpa);
    try expectImage(a, 2, 2, .gray8, &.{ 2, 3, 5, 6 });

    var b = try crop(gpa, src, .{ .x = -1, .y = -1, .width = 3, .height = 2 }, .{});
    defer b.deinit(gpa);
    try expectImage(b, 2, 1, .gray8, &.{ 1, 2 });

    var c = try crop(gpa, src, .{ .x = 2, .y = 1, .width = 10, .height = 10 }, .{});
    defer c.deinit(gpa);
    try expectImage(c, 1, 1, .gray8, &.{6});

    try std.testing.expectError(error.Corrupt, crop(gpa, src, .{ .x = 3, .y = 0, .width = 1, .height = 1 }, .{}));
    try std.testing.expectError(error.Corrupt, crop(gpa, src, .{ .x = 0, .y = 0, .width = 0, .height = 1 }, .{}));

    var d = try crop(gpa, src, .{ .x = -1000, .y = -1000, .width = 0xFFFFFFFF, .height = 0xFFFFFFFF }, .{});
    defer d.deinit(gpa);
    try expectSame(src, d);

    try std.testing.expectEqualSlices(u8, before, src.pixels);
}

fn paddedSource(gpa: std.mem.Allocator, data: []const u8) !Image {
    const pixels = try gpa.alloc(u8, 16);
    @memset(pixels, 0xEE);
    @memcpy(pixels[0..6], data[0..6]);
    @memcpy(pixels[8..14], data[6..12]);
    return .{ .width = 2, .height = 2, .format = .rgb8, .stride = 8, .pixels = pixels };
}

test "transform: a source stride larger than a row" {
    const gpa = std.testing.allocator;
    const data = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
    var packed_img = try makeImage(gpa, 2, 2, .rgb8, &data);
    defer packed_img.deinit(gpa);
    var padded = try paddedSource(gpa, &data);
    defer padded.deinit(gpa);
    const before = try gpa.dupe(u8, padded.pixels);
    defer gpa.free(before);

    const rect: Rect = .{ .x = 1, .y = 0, .width = 1, .height = 2 };
    var crop_p = try crop(gpa, packed_img, rect, .{});
    defer crop_p.deinit(gpa);
    var crop_s = try crop(gpa, padded, rect, .{});
    defer crop_s.deinit(gpa);
    try expectSame(crop_p, crop_s);

    var flip_p = try flip(gpa, packed_img, .{});
    defer flip_p.deinit(gpa);
    var flip_s = try flip(gpa, padded, .{});
    defer flip_s.deinit(gpa);
    try expectSame(flip_p, flip_s);

    var flop_p = try flop(gpa, packed_img, .{});
    defer flop_p.deinit(gpa);
    var flop_s = try flop(gpa, padded, .{});
    defer flop_s.deinit(gpa);
    try expectSame(flop_p, flop_s);

    inline for (.{ Turn.cw90, Turn.cw180, Turn.cw270 }) |turn| {
        var p = try rotate(gpa, packed_img, turn, .{});
        defer p.deinit(gpa);
        var s = try rotate(gpa, padded, turn, .{});
        defer s.deinit(gpa);
        try expectSame(p, s);
    }

    try std.testing.expectEqualSlices(u8, before, padded.pixels);
}

test "transform: rotate checks the result limits" {
    const gpa = std.testing.allocator;
    var src = try Image.init(gpa, 4, 1, .gray8, .{});
    defer src.deinit(gpa);
    try std.testing.expectError(error.OverLimit, rotate(gpa, src, .cw90, .{ .max_height = 3 }));
}
