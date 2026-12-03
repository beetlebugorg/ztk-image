//! The reader and the writer of TGA (Truevision Targa). The decoder reads
//! the 18 byte header, skips the image ID and the color map, then reads the
//! pixels in rows or in RLE packets. The encoder writes an uncompressed or
//! RLE image with the origin at the top left.
// SPDX-License-Identifier: MIT

const std = @import("std");
const core = @import("../core/core.zig");
const Image = @import("../core/image.zig").Image;

const header_len = 18;

const Header = struct {
    id_len: u8,
    map_type: u8,
    image_type: u8,
    map_first: u16,
    map_len: u16,
    map_entry_size: u8,
    width: u16,
    height: u16,
    depth: u8,
    descriptor: u8,
};

const PixelKind = enum {
    gray8,
    gray_alpha8,
    bgr8,
    bgra8,
    color16,
    index8,
};

fn parseHeader(bytes: []const u8) Header {
    return .{
        .id_len = bytes[0],
        .map_type = bytes[1],
        .image_type = bytes[2],
        .map_first = std.mem.readInt(u16, bytes[3..5], .little),
        .map_len = std.mem.readInt(u16, bytes[5..7], .little),
        .map_entry_size = bytes[7],
        .width = std.mem.readInt(u16, bytes[12..14], .little),
        .height = std.mem.readInt(u16, bytes[14..16], .little),
        .depth = bytes[16],
        .descriptor = bytes[17],
    };
}

/// Gives true when the 18 bytes of the header have valid values. TGA has
/// no magic, so this test is weaker than the test of other formats.
pub fn detect(bytes: []const u8) bool {
    if (bytes.len < header_len) return false;
    const h = parseHeader(bytes);
    if (h.map_type > 1) return false;
    const type_ok = switch (h.image_type) {
        1, 2, 3, 9, 10, 11 => true,
        else => false,
    };
    if (!type_ok) return false;
    const depth_ok = switch (h.depth) {
        8, 15, 16, 24, 32 => true,
        else => false,
    };
    return depth_ok and h.width != 0 and h.height != 0;
}

fn expand5(value: u16) u8 {
    const c: u8 = @intCast(value & 0x1f);
    return (c << 3) | (c >> 2);
}

fn convert(dst: []u8, src: []const u8, kind: PixelKind, alpha: bool) void {
    switch (kind) {
        .gray8 => dst[0] = src[0],
        .gray_alpha8 => {
            dst[0] = src[0];
            dst[1] = src[1];
        },
        .bgr8 => {
            dst[0] = src[2];
            dst[1] = src[1];
            dst[2] = src[0];
        },
        .bgra8 => {
            dst[0] = src[2];
            dst[1] = src[1];
            dst[2] = src[0];
            dst[3] = src[3];
        },
        .color16 => {
            const v = std.mem.readInt(u16, src[0..2], .little);
            dst[0] = expand5(v >> 10);
            dst[1] = expand5(v >> 5);
            dst[2] = expand5(v);
            if (alpha) dst[3] = if ((v & 0x8000) != 0) 255 else 0;
        },
        .index8 => unreachable,
    }
}

fn putPixel(
    image: *Image,
    h: Header,
    index: usize,
    src: []const u8,
    kind: PixelKind,
    alpha: bool,
    map: []const u8,
    map_entry_bytes: usize,
    map_kind: PixelKind,
    map_alpha: bool,
) core.Error!void {
    var source = src;
    var source_kind = kind;
    var source_alpha = alpha;
    if (kind == .index8) {
        const v: u32 = src[0];
        const first: u32 = h.map_first;
        if (v < first or v >= first + @as(u32, h.map_len)) return error.Corrupt;
        const entry_index = @as(usize, @intCast(v - first));
        const offset = std.math.mul(usize, entry_index, map_entry_bytes) catch return error.Corrupt;
        source = map[offset..][0..map_entry_bytes];
        source_kind = map_kind;
        source_alpha = map_alpha;
    }
    const width = @as(usize, h.width);
    const data_y = index / width;
    const data_x = index % width;
    const out_y = if ((h.descriptor & 0x20) != 0)
        data_y
    else
        @as(usize, h.height) - 1 - data_y;
    const out_x = if ((h.descriptor & 0x10) != 0) width - 1 - data_x else data_x;
    const out = image.row(@intCast(out_y));
    const dst = out[out_x * image.format.bytes() ..][0..image.format.bytes()];
    convert(dst, source, source_kind, source_alpha);
}

/// Reads a TGA image. The image ID and the color map are skipped or read
/// before the pixels. Bytes after the pixel data are not read.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, limits: core.Limits) core.Error!Image {
    if (bytes.len < header_len) return error.CutShort;
    if (!detect(bytes)) return error.NotThisFormat;
    const h = parseHeader(bytes);
    if ((h.descriptor & 0xc0) != 0) return error.NotSupported;
    const alpha_bits = h.descriptor & 0x0f;
    const t = h.image_type;

    if (t == 1 or t == 9) {
        if (h.map_type == 0) return error.Corrupt;
        if (h.depth == 16) return error.NotSupported;
        if (h.depth != 8) return error.Corrupt;
    }
    if ((t == 2 or t == 10) and h.depth == 8) return error.Corrupt;
    if ((t == 3 or t == 11) and h.depth != 8 and h.depth != 16) return error.Corrupt;

    var map_entry_bytes: usize = 0;
    if (h.map_type == 1) {
        map_entry_bytes = switch (h.map_entry_size) {
            15, 16 => 2,
            24 => 3,
            32 => 4,
            else => return error.Corrupt,
        };
        if (h.map_len == 0 and (t == 1 or t == 9)) return error.Corrupt;
        if ((h.map_entry_size == 15 or h.map_entry_size == 16) and alpha_bits > 1) {
            return error.Corrupt;
        }
    }
    if ((t == 2 or t == 10) and (h.depth == 15 or h.depth == 16) and alpha_bits > 1) {
        return error.Corrupt;
    }

    var kind: PixelKind = undefined;
    var format: core.PixelFormat = undefined;
    var source_bpp: usize = undefined;
    var map_kind: PixelKind = .gray8;
    var map_alpha = false;
    if (t == 1 or t == 9) {
        kind = .index8;
        source_bpp = 1;
        switch (h.map_entry_size) {
            15 => map_kind = .color16,
            16 => {
                map_kind = .color16;
                map_alpha = alpha_bits == 1;
            },
            24 => map_kind = .bgr8,
            32 => map_kind = .bgra8,
            else => unreachable,
        }
        format = switch (h.map_entry_size) {
            15 => .rgb8,
            16 => if (alpha_bits == 1) .rgba8 else .rgb8,
            24 => .rgb8,
            32 => .rgba8,
            else => unreachable,
        };
    } else if (t == 2 or t == 10) {
        switch (h.depth) {
            15 => {
                kind = .color16;
                format = .rgb8;
                source_bpp = 2;
            },
            16 => {
                kind = .color16;
                format = if (alpha_bits == 1) .rgba8 else .rgb8;
                source_bpp = 2;
            },
            24 => {
                kind = .bgr8;
                format = .rgb8;
                source_bpp = 3;
            },
            32 => {
                kind = .bgra8;
                format = .rgba8;
                source_bpp = 4;
            },
            else => unreachable,
        }
    } else {
        if (h.depth == 8) {
            kind = .gray8;
            format = .gray8;
            source_bpp = 1;
        } else {
            kind = .gray_alpha8;
            format = .gray_alpha8;
            source_bpp = 2;
        }
    }

    var pos: usize = header_len;
    if (h.id_len > bytes.len - pos) return error.CutShort;
    pos += h.id_len;

    var map: []const u8 = &.{};
    if (h.map_type == 1) {
        const map_bytes = std.math.mul(usize, h.map_len, map_entry_bytes) catch return error.OverLimit;
        if (map_bytes > bytes.len - pos) return error.CutShort;
        map = bytes[pos..][0..map_bytes];
        pos += map_bytes;
    }

    var image = try Image.init(gpa, h.width, h.height, format, limits);
    errdefer image.deinit(gpa);

    const count = std.math.mul(usize, h.width, h.height) catch return error.OverLimit;
    const alpha = format == .rgba8;
    if (t == 1 or t == 2 or t == 3) {
        const total = std.math.mul(usize, count, source_bpp) catch return error.OverLimit;
        if (total > bytes.len - pos) return error.CutShort;
        for (0..count) |i| {
            const src = bytes[pos + i * source_bpp ..][0..source_bpp];
            try putPixel(&image, h, i, src, kind, alpha, map, map_entry_bytes, map_kind, map_alpha);
        }
        return image;
    }

    var i: usize = 0;
    while (i < count) {
        if (pos >= bytes.len) return error.CutShort;
        const packet = bytes[pos];
        pos += 1;
        const n = @as(usize, packet & 0x7f) + 1;
        if (n > count - i) return error.Corrupt;
        if ((packet & 0x80) != 0) {
            if (source_bpp > bytes.len - pos) return error.CutShort;
            const src = bytes[pos..][0..source_bpp];
            pos += source_bpp;
            for (0..n) |_| {
                try putPixel(&image, h, i, src, kind, alpha, map, map_entry_bytes, map_kind, map_alpha);
                i += 1;
            }
        } else {
            const byte_count = std.math.mul(usize, n, source_bpp) catch return error.OverLimit;
            if (byte_count > bytes.len - pos) return error.CutShort;
            for (0..n) |_| {
                const src = bytes[pos..][0..source_bpp];
                pos += source_bpp;
                try putPixel(&image, h, i, src, kind, alpha, map, map_entry_bytes, map_kind, map_alpha);
                i += 1;
            }
        }
    }
    return image;
}

/// The options of `encode`. `rle` selects the run length encoded form.
pub const EncodeOptions = struct {
    rle: bool = false,
};

fn appendPixel(gpa: std.mem.Allocator, out: *std.ArrayList(u8), src: []const u8, format: core.PixelFormat) !void {
    switch (format) {
        .gray8 => try out.append(gpa, src[0]),
        .gray_alpha8 => try out.appendSlice(gpa, src[0..2]),
        .rgb8 => try out.appendSlice(gpa, &.{ src[2], src[1], src[0] }),
        .rgba8 => try out.appendSlice(gpa, &.{ src[2], src[1], src[0], src[3] }),
    }
}

/// Writes a TGA image with the origin at the top left.
pub fn encode(gpa: std.mem.Allocator, image: Image, options: EncodeOptions) core.Error![]u8 {
    if (image.width > 0xffff or image.height > 0xffff) return error.NotSupported;
    const base_type: u8 = switch (image.format) {
        .gray8, .gray_alpha8 => 3,
        .rgb8, .rgba8 => 2,
    };
    const depth: u8 = switch (image.format) {
        .gray8 => 8,
        .gray_alpha8 => 16,
        .rgb8 => 24,
        .rgba8 => 32,
    };
    const descriptor: u8 = switch (image.format) {
        .gray8, .rgb8 => 0x20,
        .gray_alpha8, .rgba8 => 0x28,
    };
    const channels = image.format.bytes();
    const width: usize = image.width;
    const row_bytes = std.math.mul(usize, width, channels) catch return error.OverLimit;
    if (image.stride < row_bytes) return error.Corrupt;
    const data_len = std.math.mul(usize, image.stride, image.height) catch return error.OverLimit;
    if (image.pixels.len < data_len) return error.Corrupt;

    var header: [header_len]u8 = @splat(0);
    header[2] = if (options.rle) base_type + 8 else base_type;
    std.mem.writeInt(u16, header[12..14], @intCast(image.width), .little);
    std.mem.writeInt(u16, header[14..16], @intCast(image.height), .little);
    header[16] = depth;
    header[17] = descriptor;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, &header);

    for (0..@as(usize, image.height)) |y| {
        const src = image.row(@intCast(y));
        if (!options.rle) {
            for (0..width) |x| {
                try appendPixel(gpa, &out, src[x * channels ..][0..channels], image.format);
            }
            continue;
        }
        var i: usize = 0;
        while (i < width) {
            const first = src[i * channels ..][0..channels];
            const max_run = @min(128, width - i);
            var run: usize = 1;
            while (run < max_run and std.mem.eql(u8, first, src[(i + run) * channels ..][0..channels])) {
                run += 1;
            }
            if (run >= 2) {
                try out.append(gpa, 0x80 | @as(u8, @intCast(run - 1)));
                try appendPixel(gpa, &out, first, image.format);
                i += run;
                continue;
            }
            var end = i;
            while (end + 1 < width and end - i + 1 < 128) {
                const next = end + 1;
                if (next == width - 1) {
                    end = next;
                    break;
                }
                const next_pixel = src[next * channels ..][0..channels];
                const after = src[(next + 1) * channels ..][0..channels];
                if (!std.mem.eql(u8, next_pixel, after)) {
                    end = next;
                } else break;
            }
            try out.append(gpa, @intCast(end - i));
            for (i..end + 1) |k| {
                try appendPixel(gpa, &out, src[k * channels ..][0..channels], image.format);
            }
            i = end + 1;
        }
    }
    return out.toOwnedSlice(gpa);
}

fn testHeader(image_type: u8, width: u16, height: u16, depth: u8, descriptor: u8) [header_len]u8 {
    var h: [header_len]u8 = @splat(0);
    h[2] = image_type;
    std.mem.writeInt(u16, h[12..14], width, .little);
    std.mem.writeInt(u16, h[14..16], height, .little);
    h[16] = depth;
    h[17] = descriptor;
    return h;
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

test "tga: detect a valid header" {
    const valid = testHeader(2, 2, 2, 24, 0x20);
    try std.testing.expect(detect(&valid));
    var bad_type = valid;
    bad_type[2] = 4;
    try std.testing.expect(!detect(&bad_type));
    var bad_depth = valid;
    bad_depth[16] = 12;
    try std.testing.expect(!detect(&bad_depth));
    var zero_width = valid;
    std.mem.writeInt(u16, zero_width[12..14], 0, .little);
    try std.testing.expect(!detect(&zero_width));
    try std.testing.expect(!detect(valid[0..17]));
}

test "tga: type 2 depth 24 with the origin at the bottom left" {
    const gpa = std.testing.allocator;
    const file = testHeader(2, 2, 2, 24, 0x00) ++ [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
    var image = try decode(gpa, &file, .{});
    defer image.deinit(gpa);
    try std.testing.expectEqual(core.PixelFormat.rgb8, image.format);
    try std.testing.expectEqualSlices(u8, &.{ 9, 8, 7, 12, 11, 10 }, image.row(0));
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 6, 5, 4 }, image.row(1));
}

test "tga: the descriptor sets the row order and the column order" {
    const gpa = std.testing.allocator;
    const pixels = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
    const top = testHeader(2, 2, 2, 24, 0x20) ++ pixels;
    var top_image = try decode(gpa, &top, .{});
    defer top_image.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 6, 5, 4 }, top_image.row(0));

    const right = testHeader(2, 2, 2, 24, 0x10) ++ pixels;
    var right_image = try decode(gpa, &right, .{});
    defer right_image.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 12, 11, 10, 9, 8, 7 }, right_image.row(0));

    const both = testHeader(2, 2, 2, 24, 0x30) ++ pixels;
    var both_image = try decode(gpa, &both, .{});
    defer both_image.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 6, 5, 4, 3, 2, 1 }, both_image.row(0));
}

test "tga: type 10 reads run and raw packets" {
    const gpa = std.testing.allocator;
    const file = testHeader(10, 2, 2, 24, 0x20) ++ [_]u8{ 0x81, 1, 2, 3, 0x01, 4, 5, 6, 7, 8, 9 };
    var image = try decode(gpa, &file, .{});
    defer image.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 3, 2, 1, 6, 5, 4, 9, 8, 7 }, image.pixels);
}

test "tga: an RLE packet can cross a row and cannot pass the last pixel" {
    const gpa = std.testing.allocator;
    const across = testHeader(10, 2, 2, 24, 0x20) ++ [_]u8{ 0x83, 1, 2, 3 };
    var image = try decode(gpa, &across, .{});
    defer image.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 3, 2, 1, 3, 2, 1, 3, 2, 1 }, image.pixels);

    const past = testHeader(10, 2, 2, 24, 0x20) ++ [_]u8{ 0x84, 1, 2, 3 };
    try std.testing.expectError(error.Corrupt, decode(gpa, &past, .{}));
}

test "tga: depth 16 color with one alpha bit" {
    const gpa = std.testing.allocator;
    const data = [_]u8{ 0x00, 0xfc, 0xe0, 0x03, 0x1f, 0x00, 0x10, 0x42 };
    const rgba = testHeader(2, 1, 4, 16, 0x21) ++ data;
    var image = try decode(gpa, &rgba, .{});
    defer image.deinit(gpa);
    try std.testing.expectEqual(core.PixelFormat.rgba8, image.format);
    try std.testing.expectEqualSlices(u8, &.{
        255, 0,   0,   255,
        0,   255, 0,   0,
        0,   0,   255, 0,
        132, 132, 132, 0,
    }, image.pixels);

    const rgb = testHeader(2, 1, 4, 16, 0x20) ++ data;
    var rgb_image = try decode(gpa, &rgb, .{});
    defer rgb_image.deinit(gpa);
    try std.testing.expectEqual(core.PixelFormat.rgb8, rgb_image.format);
    try std.testing.expectEqualSlices(u8, &.{
        255, 0,   0,
        0,   255, 0,
        0,   0,   255,
        132, 132, 132,
    }, rgb_image.pixels);
}

test "tga: type 3 gives gray8 or gray_alpha8" {
    const gpa = std.testing.allocator;
    const gray = testHeader(3, 2, 1, 8, 0x20) ++ [_]u8{ 10, 20 };
    var gray_image = try decode(gpa, &gray, .{});
    defer gray_image.deinit(gpa);
    try std.testing.expectEqual(core.PixelFormat.gray8, gray_image.format);
    try std.testing.expectEqualSlices(u8, &.{ 10, 20 }, gray_image.pixels);

    const gray_alpha = testHeader(3, 1, 1, 16, 0x20) ++ [_]u8{ 50, 200 };
    var alpha_image = try decode(gpa, &gray_alpha, .{});
    defer alpha_image.deinit(gpa);
    try std.testing.expectEqual(core.PixelFormat.gray_alpha8, alpha_image.format);
    try std.testing.expectEqualSlices(u8, &.{ 50, 200 }, alpha_image.pixels);
}

fn mapHeader(
    image_type: u8,
    first: u16,
    length: u16,
    entry_size: u8,
    width: u16,
    height: u16,
    depth: u8,
    descriptor: u8,
) [header_len]u8 {
    var h = testHeader(image_type, width, height, depth, descriptor);
    h[1] = 1;
    std.mem.writeInt(u16, h[3..5], first, .little);
    std.mem.writeInt(u16, h[5..7], length, .little);
    h[7] = entry_size;
    return h;
}

test "tga: type 1 reads a color map" {
    const gpa = std.testing.allocator;
    const map = [_]u8{ 0, 0, 255, 0, 255, 0 };
    const file = mapHeader(1, 0, 2, 24, 2, 2, 8, 0x20) ++ map ++ [_]u8{ 0, 1, 1, 0 };
    var image = try decode(gpa, &file, .{});
    defer image.deinit(gpa);
    try std.testing.expectEqual(core.PixelFormat.rgb8, image.format);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 0, 255, 0, 0, 255, 0, 255, 0, 0 }, image.pixels);

    const bad = mapHeader(1, 0, 2, 24, 2, 2, 8, 0x20) ++ map ++ [_]u8{ 0, 1, 1, 2 };
    try std.testing.expectError(error.Corrupt, decode(gpa, &bad, .{}));

    const rle = mapHeader(9, 0, 2, 24, 2, 2, 8, 0x20) ++ map ++ [_]u8{ 0x83, 1 };
    var rle_image = try decode(gpa, &rle, .{});
    defer rle_image.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 0, 255, 0, 0, 255, 0, 0, 255, 0 }, rle_image.pixels);
}

test "tga: a color map with a first entry index" {
    const gpa = std.testing.allocator;
    const map = [_]u8{ 0, 0, 255, 0, 255, 0 };
    const file = mapHeader(1, 5, 2, 24, 1, 1, 8, 0x20) ++ map ++ [_]u8{6};
    var image = try decode(gpa, &file, .{});
    defer image.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0 }, image.pixels);

    const bad = mapHeader(1, 5, 2, 24, 1, 1, 8, 0x20) ++ map ++ [_]u8{4};
    try std.testing.expectError(error.Corrupt, decode(gpa, &bad, .{}));
}

test "tga: a color map with 32 bit entries gives rgba8" {
    const gpa = std.testing.allocator;
    const file = mapHeader(1, 0, 1, 32, 1, 1, 8, 0x20) ++ [_]u8{ 1, 2, 3, 4, 0 };
    var image = try decode(gpa, &file, .{});
    defer image.deinit(gpa);
    try std.testing.expectEqual(core.PixelFormat.rgba8, image.format);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 4 }, image.pixels);
}

test "tga: the image ID is skipped" {
    const gpa = std.testing.allocator;
    var header = testHeader(2, 1, 1, 24, 0x20);
    header[0] = 3;
    const file = header ++ [_]u8{ 9, 9, 9, 1, 2, 3 };
    var image = try decode(gpa, &file, .{});
    defer image.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1 }, image.pixels);
}

test "tga: round trip the four pixel formats" {
    const gpa = std.testing.allocator;
    const formats = [_]core.PixelFormat{ .gray8, .gray_alpha8, .rgb8, .rgba8 };
    for (formats) |format| {
        var image = try Image.init(gpa, 5, 3, format, .{});
        defer image.deinit(gpa);
        const channels = format.bytes();
        for (0..3) |y| {
            for (0..5) |x| {
                const px = image.row(@intCast(y))[x * channels ..][0..channels];
                for (px, 0..) |*byte, c| {
                    byte.* = @intCast((x / 3) * 40 + y * 20 + c * 7 + 1);
                }
            }
        }
        for ([_]bool{ false, true }) |rle| {
            const encoded = try encode(gpa, image, .{ .rle = rle });
            defer gpa.free(encoded);
            var decoded = try decode(gpa, encoded, .{});
            defer decoded.deinit(gpa);
            try expectSamePixels(image, decoded);
        }
    }
}

test "tga: the RLE encoder writes runs and raw packets" {
    const gpa = std.testing.allocator;
    const data = [_]u8{ 1, 2, 3, 4, 5, 6, 4, 5, 6, 7, 8, 9 };
    var image = try makeImage(gpa, 4, 1, .rgb8, &data);
    defer image.deinit(gpa);
    const encoded = try encode(gpa, image, .{ .rle = true });
    defer gpa.free(encoded);
    try std.testing.expectEqual(@as(u8, 10), encoded[2]);
    try std.testing.expectEqualSlices(u8, &.{
        0x00, 3, 2, 1,
        0x81, 6, 5, 4,
        0x00, 9, 8, 7,
    }, encoded[header_len..]);
}

test "tga: the encoder writes the header and the BGR pixels" {
    const gpa = std.testing.allocator;
    var image = try makeImage(gpa, 2, 1, .rgb8, &.{ 1, 2, 3, 1, 2, 3 });
    defer image.deinit(gpa);
    const encoded = try encode(gpa, image, .{});
    defer gpa.free(encoded);
    const expected = [_]u8{
        0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x02, 0x00, 0x01, 0x00, 0x18, 0x20,
        0x03, 0x02, 0x01, 0x03, 0x02, 0x01,
    };
    try std.testing.expectEqualSlices(u8, &expected, encoded);
}

test "tga: each cut of the header and the pixels gives cut short" {
    const gpa = std.testing.allocator;
    const file = testHeader(2, 2, 2, 24, 0x00) ++ [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
    for (0..file.len) |len| {
        try std.testing.expectError(error.CutShort, decode(gpa, file[0..len], .{}));
    }
    var image = try decode(gpa, &file, .{});
    defer image.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 9, 8, 7, 12, 11, 10 }, image.row(0));
}

test "tga: each decode case gives its error" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.CutShort, decode(gpa, &.{}, .{}));

    const not_tga = testHeader(4, 1, 1, 8, 0);
    try std.testing.expectError(error.NotThisFormat, decode(gpa, &not_tga, .{}));

    const interleave = testHeader(2, 1, 1, 24, 0x40);
    try std.testing.expectError(error.NotSupported, decode(gpa, &interleave, .{}));

    const no_map = testHeader(1, 1, 1, 8, 0x20);
    try std.testing.expectError(error.Corrupt, decode(gpa, &no_map, .{}));

    const index16 = mapHeader(1, 0, 1, 24, 1, 1, 16, 0x20);
    try std.testing.expectError(error.NotSupported, decode(gpa, &index16, .{}));

    const index24 = mapHeader(1, 0, 1, 24, 1, 1, 24, 0x20);
    try std.testing.expectError(error.Corrupt, decode(gpa, &index24, .{}));

    const bad_entry = mapHeader(1, 0, 1, 8, 1, 1, 8, 0x20);
    try std.testing.expectError(error.Corrupt, decode(gpa, &bad_entry, .{}));

    const empty_map = mapHeader(1, 0, 0, 24, 1, 1, 8, 0x20);
    try std.testing.expectError(error.Corrupt, decode(gpa, &empty_map, .{}));

    const color8 = testHeader(2, 1, 1, 8, 0x20);
    try std.testing.expectError(error.Corrupt, decode(gpa, &color8, .{}));

    const gray24 = testHeader(3, 1, 1, 24, 0x20);
    try std.testing.expectError(error.Corrupt, decode(gpa, &gray24, .{}));

    const alpha2 = testHeader(2, 1, 1, 16, 0x22);
    try std.testing.expectError(error.Corrupt, decode(gpa, &alpha2, .{}));

    const map_alpha2 = mapHeader(1, 0, 1, 16, 1, 1, 8, 0x22);
    try std.testing.expectError(error.Corrupt, decode(gpa, &map_alpha2, .{}));

    const map = [_]u8{ 1, 2, 3 };
    const color_with_map = mapHeader(2, 0, 1, 24, 1, 1, 24, 0x20) ++ map ++ [_]u8{ 4, 5, 6 };
    var color_image = try decode(gpa, &color_with_map, .{});
    defer color_image.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 6, 5, 4 }, color_image.pixels);

    const gray_with_map = mapHeader(3, 0, 1, 24, 1, 1, 8, 0x20) ++ map ++ [_]u8{7};
    var gray_image = try decode(gpa, &gray_with_map, .{});
    defer gray_image.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{7}, gray_image.pixels);
}

test "tga: the limits apply before the pixels are read" {
    const gpa = std.testing.allocator;
    const header = testHeader(2, 300, 300, 24, 0x20);
    try std.testing.expectError(error.OverLimit, decode(gpa, &header, .{ .max_pixels = 1000 }));
}

test "tga: bytes after the pixel data are ignored" {
    const gpa = std.testing.allocator;
    const footer = [_]u8{
        'T', 'R', 'U', 'E', 'V', 'I', 'S', 'I', 'O', 'N', '-', 'X', 'F', 'I', 'L', 'E', '.', 0,
    };
    const file = testHeader(2, 2, 2, 24, 0x00) ++
        [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 } ++
        footer;
    var image = try decode(gpa, &file, .{});
    defer image.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 9, 8, 7, 12, 11, 10 }, image.row(0));
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 6, 5, 4 }, image.row(1));
}

test "tga: mutated files give an image or an error" {
    const gpa = std.testing.allocator;
    const map = [_]u8{ 0, 0, 255, 0, 255, 0 };
    const seeds = [_][]const u8{
        &(testHeader(2, 2, 2, 24, 0x00) ++ [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 }),
        &(testHeader(10, 2, 2, 24, 0x20) ++ [_]u8{ 0x81, 1, 2, 3, 0x01, 4, 5, 6, 7, 8, 9 }),
        &(mapHeader(9, 0, 2, 24, 2, 2, 8, 0x20) ++ map ++ [_]u8{ 0x81, 1, 0x01, 0, 1 }),
        &(mapHeader(1, 5, 2, 16, 2, 1, 8, 0x21) ++ [_]u8{ 0, 0x80, 0x1f, 0 } ++ [_]u8{ 5, 6 }),
        &(testHeader(11, 2, 2, 16, 0x28) ++ [_]u8{ 0x83, 50, 200 }),
    };
    var prng = std.Random.DefaultPrng.init(0x7a6a);
    const random = prng.random();
    var buf: [64]u8 = undefined;
    for (seeds) |seed| {
        for (0..4000) |_| {
            const len = seed.len;
            @memcpy(buf[0..len], seed);
            const flips = random.uintLessThan(usize, 4) + 1;
            for (0..flips) |_| buf[random.uintLessThan(usize, len)] = random.int(u8);
            const cut = if (random.boolean()) len else random.uintLessThan(usize, len + 1);
            if (decode(gpa, buf[0..cut], .{ .max_pixels = 1 << 20 })) |image| {
                var img = image;
                img.deinit(gpa);
            } else |_| {}
        }
    }
}
