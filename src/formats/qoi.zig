//! The reader and the writer of QOI (Quite OK Image). The decoder reads the
//! header, then the chunks: an index, a difference, a luma difference, a run,
//! or a full RGB or RGBA pixel. It keeps the index of 64 pixels and the last
//! pixel. The encoder uses the same chunks and writes the end marker.
// SPDX-License-Identifier: MIT

const std = @import("std");
const core = @import("../core/core.zig");
const Image = @import("../core/image.zig").Image;

const end_marker = [8]u8{ 0, 0, 0, 0, 0, 0, 0, 1 };

const Pixel = struct {
    r: u8 = 0,
    g: u8 = 0,
    b: u8 = 0,
    a: u8 = 0,

    fn eql(self: Pixel, other: Pixel) bool {
        return self.r == other.r and self.g == other.g and
            self.b == other.b and self.a == other.a;
    }
};

fn hash(px: Pixel) usize {
    return (@as(usize, px.r) * 3 + @as(usize, px.g) * 5 +
        @as(usize, px.b) * 7 + @as(usize, px.a) * 11) % 64;
}

fn addDelta(base: u8, delta: i32) u8 {
    return @intCast((@as(i32, base) + delta) & 0xff);
}

/// Gives true when the bytes start with the magic `qoif`.
pub fn detect(bytes: []const u8) bool {
    return bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "qoif");
}

/// Reads a QOI image. Three channels give `rgb8`, four channels give
/// `rgba8`. The end marker must follow the last pixel.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, limits: core.Limits) core.Error!Image {
    if (bytes.len < 4) return error.CutShort;
    if (!detect(bytes)) return error.NotThisFormat;
    if (bytes.len < 14) return error.CutShort;

    const width = std.mem.readInt(u32, bytes[4..8], .big);
    const height = std.mem.readInt(u32, bytes[8..12], .big);
    const channels = bytes[12];
    const colorspace = bytes[13];
    if (channels != 3 and channels != 4) return error.Corrupt;
    if (colorspace > 1) return error.Corrupt;

    const format: core.PixelFormat = if (channels == 3) .rgb8 else .rgba8;
    var image = try Image.init(gpa, width, height, format, limits);
    errdefer image.deinit(gpa);

    const count = @as(usize, width) * @as(usize, height);
    const stride: usize = channels;
    var index: [64]Pixel = @splat(.{});
    var px: Pixel = .{ .a = 255 };
    var pos: usize = 14;
    var run: u8 = 0;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        if (run > 0) {
            run -= 1;
        } else {
            if (pos >= bytes.len) return error.CutShort;
            const b1 = bytes[pos];
            pos += 1;
            if (b1 == 0xfe) {
                if (bytes.len - pos < 3) return error.CutShort;
                px.r = bytes[pos];
                px.g = bytes[pos + 1];
                px.b = bytes[pos + 2];
                pos += 3;
            } else if (b1 == 0xff) {
                if (bytes.len - pos < 4) return error.CutShort;
                px.r = bytes[pos];
                px.g = bytes[pos + 1];
                px.b = bytes[pos + 2];
                px.a = bytes[pos + 3];
                pos += 4;
            } else switch (b1 & 0xc0) {
                0x00 => px = index[b1 & 0x3f],
                0x40 => {
                    px.r = addDelta(px.r, @as(i32, (b1 >> 4) & 0x03) - 2);
                    px.g = addDelta(px.g, @as(i32, (b1 >> 2) & 0x03) - 2);
                    px.b = addDelta(px.b, @as(i32, b1 & 0x03) - 2);
                },
                0x80 => {
                    if (pos >= bytes.len) return error.CutShort;
                    const b2 = bytes[pos];
                    pos += 1;
                    const dg = @as(i32, b1 & 0x3f) - 32;
                    px.r = addDelta(px.r, dg + @as(i32, (b2 >> 4) & 0x0f) - 8);
                    px.g = addDelta(px.g, dg);
                    px.b = addDelta(px.b, dg + @as(i32, b2 & 0x0f) - 8);
                },
                else => {
                    run = b1 & 0x3f;
                    if (i + run >= count) return error.Corrupt;
                },
            }
            index[hash(px)] = px;
        }
        const out = image.pixels[i * stride ..][0..stride];
        out[0] = px.r;
        out[1] = px.g;
        out[2] = px.b;
        if (stride == 4) out[3] = px.a;
    }

    if (bytes.len - pos < end_marker.len) return error.CutShort;
    if (!std.mem.eql(u8, bytes[pos..][0..end_marker.len], &end_marker)) {
        return error.Corrupt;
    }
    return image;
}

/// Writes a QOI image. Only `rgb8` and `rgba8` are supported. The encoder
/// picks a run, an index, a difference, a luma difference, or a full pixel
/// for each pixel.
pub fn encode(gpa: std.mem.Allocator, image: Image) core.Error![]u8 {
    const channels: usize = switch (image.format) {
        .rgb8 => 3,
        .rgba8 => 4,
        else => return error.NotSupported,
    };

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "qoif");
    var header: [10]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], image.width, .big);
    std.mem.writeInt(u32, header[4..8], image.height, .big);
    header[8] = @intCast(channels);
    header[9] = 0;
    try out.appendSlice(gpa, &header);

    const count = @as(usize, image.width) * @as(usize, image.height);
    var index: [64]Pixel = @splat(.{});
    var prev: Pixel = .{ .a = 255 };
    var run: usize = 0;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const y: u32 = @intCast(i / image.width);
        const x: u32 = @intCast(i % image.width);
        const src = image.row(y)[@as(usize, x) * channels ..][0..channels];
        const px: Pixel = .{
            .r = src[0],
            .g = src[1],
            .b = src[2],
            .a = if (channels == 4) src[3] else 255,
        };

        if (px.eql(prev)) {
            run += 1;
            if (run == 62 or i == count - 1) {
                try out.append(gpa, 0xc0 | @as(u8, @intCast(run - 1)));
                run = 0;
            }
        } else {
            if (run > 0) {
                try out.append(gpa, 0xc0 | @as(u8, @intCast(run - 1)));
                run = 0;
            }
            const slot = hash(px);
            if (index[slot].eql(px)) {
                try out.append(gpa, @intCast(slot));
            } else {
                index[slot] = px;
                if (px.a == prev.a) {
                    const dr = @as(i32, px.r) - prev.r;
                    const dg = @as(i32, px.g) - prev.g;
                    const db = @as(i32, px.b) - prev.b;
                    const dr_dg = dr - dg;
                    const db_dg = db - dg;
                    if (dr >= -2 and dr <= 1 and dg >= -2 and dg <= 1 and db >= -2 and db <= 1) {
                        try out.append(gpa, 0x40 |
                            (@as(u8, @intCast(dr + 2)) << 4) |
                            (@as(u8, @intCast(dg + 2)) << 2) |
                            @as(u8, @intCast(db + 2)));
                    } else if (dg >= -32 and dg <= 31 and
                        dr_dg >= -8 and dr_dg <= 7 and
                        db_dg >= -8 and db_dg <= 7)
                    {
                        try out.append(gpa, 0x80 | @as(u8, @intCast(dg + 32)));
                        try out.append(gpa, (@as(u8, @intCast(dr_dg + 8)) << 4) |
                            @as(u8, @intCast(db_dg + 8)));
                    } else {
                        try out.append(gpa, 0xfe);
                        try out.appendSlice(gpa, &.{ px.r, px.g, px.b });
                    }
                } else {
                    try out.append(gpa, 0xff);
                    try out.appendSlice(gpa, &.{ px.r, px.g, px.b, px.a });
                }
            }
        }
        prev = px;
    }

    try out.appendSlice(gpa, &end_marker);
    return out.toOwnedSlice(gpa);
}

fn makeImage(gpa: std.mem.Allocator, width: u32, height: u32, format: core.PixelFormat, data: []const u8) !Image {
    var image = try Image.init(gpa, width, height, format, .{});
    errdefer image.deinit(gpa);
    const channels = format.bytes();
    const row_len = @as(usize, width) * channels;
    for (0..height) |y| {
        @memcpy(image.row(@intCast(y)), data[y * row_len ..][0..row_len]);
    }
    return image;
}

fn expectSamePixels(expected: Image, actual: Image) !void {
    try std.testing.expectEqual(expected.width, actual.width);
    try std.testing.expectEqual(expected.height, actual.height);
    try std.testing.expectEqual(expected.format, actual.format);
    try std.testing.expectEqualSlices(u8, expected.pixels, actual.pixels);
}

test "qoi: detect the magic" {
    try std.testing.expect(detect("qoif"));
    try std.testing.expect(detect("qoifmore"));
    try std.testing.expect(!detect("qo"));
    try std.testing.expect(!detect("xoif"));
}

test "qoi: round trip rgb8" {
    const gpa = std.testing.allocator;
    const data = [_]u8{
        255, 0,  0,  0,  255, 0,  0,   0,   255,
        10,  20, 30, 10, 20,  30, 200, 100, 50,
    };
    var image = try makeImage(gpa, 3, 2, .rgb8, &data);
    defer image.deinit(gpa);
    const encoded = try encode(gpa, image);
    defer gpa.free(encoded);
    var decoded = try decode(gpa, encoded, .{});
    defer decoded.deinit(gpa);
    try expectSamePixels(image, decoded);
}

test "qoi: round trip rgba8" {
    const gpa = std.testing.allocator;
    const data = [_]u8{
        255, 0,  0,  255, 0,  255, 0,  128, 0,   0,   255, 0,
        10,  20, 30, 255, 10, 20,  30, 255, 200, 100, 50,  1,
    };
    var image = try makeImage(gpa, 3, 2, .rgba8, &data);
    defer image.deinit(gpa);
    const encoded = try encode(gpa, image);
    defer gpa.free(encoded);
    var decoded = try decode(gpa, encoded, .{});
    defer decoded.deinit(gpa);
    try expectSamePixels(image, decoded);
}

test "qoi: each chunk type" {
    const gpa = std.testing.allocator;
    const data = [_]u8{
        10,  20,  30,  255, 10,  20,  30,  255, 10, 20, 30, 255,
        11,  21,  31,  255, 19,  26,  33,  255, 10, 20, 30, 255,
        100, 150, 200, 128, 100, 150, 200, 128,
    };
    const expected = [_]u8{
        'q',  'o', 'i', 'f', 0,    0,    0,    8,    0,    0,    0,   1,   4,   0,
        0xfe, 10,  20,  30,  0xc1, 0x7f, 0xa5, 0xb5, 0x09, 0xff, 100, 150, 200, 128,
        0xc0, 0,   0,   0,   0,    0,    0,    0,    1,
    };
    var image = try makeImage(gpa, 8, 1, .rgba8, &data);
    defer image.deinit(gpa);
    const encoded = try encode(gpa, image);
    defer gpa.free(encoded);
    try std.testing.expectEqualSlices(u8, &expected, encoded);
    var decoded = try decode(gpa, encoded, .{});
    defer decoded.deinit(gpa);
    try expectSamePixels(image, decoded);
}

test "qoi: the limits refuse a large image" {
    const gpa = std.testing.allocator;
    const header = [_]u8{
        'q', 'o', 'i', 'f', 0, 0, 0, 10, 0, 0, 0, 10, 3, 0,
    };
    try std.testing.expectError(error.OverLimit, decode(gpa, &header, .{ .max_pixels = 50 }));
    try std.testing.expectError(error.OverLimit, decode(gpa, &header, .{ .max_width = 9 }));
}

test "qoi: a cut at each byte gives cut short" {
    const gpa = std.testing.allocator;
    const file = [_]u8{
        'q',  'o', 'i', 'f', 0, 0, 0, 1, 0, 0, 0, 1, 3, 1,
        0xfe, 1,   2,   3,   0, 0, 0, 0, 0, 0, 0, 1,
    };
    for (0..file.len) |len| {
        try std.testing.expectError(error.CutShort, decode(gpa, file[0..len], .{}));
    }
    var image = try decode(gpa, &file, .{});
    defer image.deinit(gpa);
    try std.testing.expectEqual(core.PixelFormat.rgb8, image.format);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, image.pixels);
}

test "qoi: corrupt fields" {
    const gpa = std.testing.allocator;
    var file = [_]u8{
        'q',  'o', 'i', 'f', 0, 0, 0, 1, 0, 0, 0, 1, 3, 0,
        0xfe, 1,   2,   3,   0, 0, 0, 0, 0, 0, 0, 1,
    };
    file[12] = 2;
    try std.testing.expectError(error.Corrupt, decode(gpa, &file, .{}));
    file[12] = 3;
    file[13] = 2;
    try std.testing.expectError(error.Corrupt, decode(gpa, &file, .{}));
    file[13] = 0;
    file[file.len - 1] = 0;
    try std.testing.expectError(error.Corrupt, decode(gpa, &file, .{}));
    file[file.len - 1] = 1;
    file[0] = 'x';
    try std.testing.expectError(error.NotThisFormat, decode(gpa, &file, .{}));
    file[0] = 'q';

    var zero = file;
    std.mem.writeInt(u32, zero[4..8], 0, .big);
    try std.testing.expectError(error.Corrupt, decode(gpa, &zero, .{}));

    const overrun = [_]u8{
        'q',  'o', 'i', 'f', 0, 0, 0, 1, 0, 0, 0, 1, 3, 0,
        0xc1, 0,   0,   0,   0, 0, 0, 0, 1,
    };
    try std.testing.expectError(error.Corrupt, decode(gpa, &overrun, .{}));

    const cut_rgb = [_]u8{
        'q', 'o', 'i', 'f', 0, 0, 0, 1, 0, 0, 0, 1, 3, 0, 0xfe, 1, 2,
    };
    try std.testing.expectError(error.CutShort, decode(gpa, &cut_rgb, .{}));
    const cut_rgba = [_]u8{
        'q', 'o', 'i', 'f', 0, 0, 0, 1, 0, 0, 0, 1, 4, 0, 0xff, 1, 2, 3,
    };
    try std.testing.expectError(error.CutShort, decode(gpa, &cut_rgba, .{}));
    const cut_luma = [_]u8{
        'q', 'o', 'i', 'f', 0, 0, 0, 1, 0, 0, 0, 1, 3, 0, 0x80,
    };
    try std.testing.expectError(error.CutShort, decode(gpa, &cut_luma, .{}));
}

test "qoi: an index of a pixel not seen before is zero" {
    const gpa = std.testing.allocator;
    const file = [_]u8{
        'q',  'o', 'i', 'f', 0, 0, 0, 1, 0, 0, 0, 1, 4, 0,
        0x00, 0,   0,   0,   0, 0, 0, 0, 1,
    };
    var image = try decode(gpa, &file, .{});
    defer image.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, image.pixels);

    var source = try Image.init(gpa, 1, 1, .rgba8, .{});
    defer source.deinit(gpa);
    const encoded = try encode(gpa, source);
    defer gpa.free(encoded);
    try std.testing.expectEqual(@as(u8, 0x00), encoded[14]);
    var round = try decode(gpa, encoded, .{});
    defer round.deinit(gpa);
    try expectSamePixels(source, round);
}

test "qoi: the encoder refuses other formats" {
    const gpa = std.testing.allocator;
    var gray = try Image.init(gpa, 1, 1, .gray8, .{});
    defer gray.deinit(gpa);
    try std.testing.expectError(error.NotSupported, encode(gpa, gray));
    var gray_alpha = try Image.init(gpa, 1, 1, .gray_alpha8, .{});
    defer gray_alpha.deinit(gpa);
    try std.testing.expectError(error.NotSupported, encode(gpa, gray_alpha));
}
