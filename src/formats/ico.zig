//! The reader of ICO and CUR files and the writer of ICO files. The reader
//! parses the directory, then each entry. An entry holds a DIB with no file
//! header, or a PNG image. The DIB reader handles 1, 4, 8, 24, and 32 bits
//! per pixel. It reads the color rows from the bottom, then the AND mask.
//! The writer stores each image as a 32-bit DIB with a mask.
// SPDX-License-Identifier: MIT

const std = @import("std");
const core = @import("../core/core.zig");
const Image = @import("../core/image.zig").Image;

pub const Kind = enum { icon, cursor };
pub const Data = enum { bmp, png };

/// One entry of the directory.
pub const Entry = struct {
    /// 1 to 256. The byte 0 of the directory means 256.
    width: u32,
    height: u32,
    /// The bit count field of an icon. 0 for a cursor.
    bit_count: u16,
    /// The hot spot of a cursor. Null for an icon.
    hotspot: ?struct { x: u16, y: u16 },
    data: Data,
    offset: u32,
    size: u32,
};

const header_len = 6;
const dir_entry_len = 16;
const dib_header_len = 40;
const png_signature = [8]u8{ 0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a };

const Rgb = struct { r: u8, g: u8, b: u8 };

fn validHeader(bytes: []const u8) bool {
    if (bytes.len < header_len) return false;
    const reserved = std.mem.readInt(u16, bytes[0..2], .little);
    const type_value = std.mem.readInt(u16, bytes[2..4], .little);
    const entry_count = std.mem.readInt(u16, bytes[4..6], .little);
    return reserved == 0 and (type_value == 1 or type_value == 2) and entry_count != 0;
}

/// Gives true when the 6 bytes of the header are valid.
pub fn detect(bytes: []const u8) bool {
    return validHeader(bytes);
}

/// Gives `.icon` or `.cursor`.
pub fn kind(bytes: []const u8) core.Error!Kind {
    if (bytes.len < header_len) return error.CutShort;
    if (!validHeader(bytes)) return error.NotThisFormat;
    const type_value = std.mem.readInt(u16, bytes[2..4], .little);
    return if (type_value == 1) .icon else .cursor;
}

/// Gives the count of entries.
pub fn count(bytes: []const u8) core.Error!u16 {
    if (bytes.len < header_len) return error.CutShort;
    if (!validHeader(bytes)) return error.NotThisFormat;
    return std.mem.readInt(u16, bytes[4..6], .little);
}

/// Reads entry `index` of the directory. It reads no pixel.
pub fn entry(bytes: []const u8, index: u16) core.Error!Entry {
    if (bytes.len < header_len) return error.CutShort;
    if (!validHeader(bytes)) return error.NotThisFormat;
    const entry_count = std.mem.readInt(u16, bytes[4..6], .little);
    if (index >= entry_count) return error.Corrupt;
    const directory_end = header_len + @as(usize, entry_count) * dir_entry_len;
    if (directory_end > bytes.len) return error.CutShort;

    const pos = header_len + @as(usize, index) * dir_entry_len;
    const width_byte = bytes[pos];
    const height_byte = bytes[pos + 1];
    const planes_or_x = std.mem.readInt(u16, bytes[pos + 4 ..][0..2], .little);
    const bit_count_or_y = std.mem.readInt(u16, bytes[pos + 6 ..][0..2], .little);
    const size = std.mem.readInt(u32, bytes[pos + 8 ..][0..4], .little);
    const offset = std.mem.readInt(u32, bytes[pos + 12 ..][0..4], .little);

    const end = @as(u64, offset) + size;
    if (end > @as(u64, bytes.len)) return error.CutShort;
    if (size < 8) return error.Corrupt;

    const data_start = @as(usize, offset);
    const is_png = std.mem.eql(u8, bytes[data_start..][0..png_signature.len], &png_signature);
    const file_kind = if (std.mem.readInt(u16, bytes[2..4], .little) == 1) Kind.icon else Kind.cursor;
    return .{
        .width = if (width_byte == 0) 256 else width_byte,
        .height = if (height_byte == 0) 256 else height_byte,
        .bit_count = if (file_kind == .icon) bit_count_or_y else 0,
        .hotspot = if (file_kind == .cursor) .{ .x = planes_or_x, .y = bit_count_or_y } else null,
        .data = if (is_png) .png else .bmp,
        .offset = offset,
        .size = size,
    };
}

fn paletteColor(data: []const u8, palette_start: usize, index: u32, palette_count: u32) core.Error!Rgb {
    if (index >= palette_count) return error.Corrupt;
    const pos = palette_start + @as(usize, index) * 4;
    return .{ .r = data[pos + 2], .g = data[pos + 1], .b = data[pos] };
}

fn maskBit(row_bytes: []const u8, x: usize) u8 {
    const shift = @as(u3, @intCast(7 - (x & 7)));
    return (row_bytes[x >> 3] >> shift) & 1;
}

fn decodeDib(gpa: std.mem.Allocator, data: []const u8, limits: core.Limits) core.Error!Image {
    if (data.len < 4) return error.CutShort;
    const header_size = std.mem.readInt(u32, data[0..4], .little);
    if (header_size != dib_header_len) return error.NotSupported;
    if (data.len < dib_header_len) return error.CutShort;

    const width_signed = std.mem.readInt(i32, data[4..8], .little);
    const height_signed = std.mem.readInt(i32, data[8..12], .little);
    const bit_count = std.mem.readInt(u16, data[14..16], .little);
    const compression = std.mem.readInt(u32, data[16..20], .little);
    const colors_used = std.mem.readInt(u32, data[32..36], .little);

    if (width_signed <= 0) return error.Corrupt;
    if (height_signed <= 0 or (height_signed & 1) != 0) return error.Corrupt;
    if (bit_count == 16) return error.NotSupported;
    if (bit_count != 1 and bit_count != 4 and bit_count != 8 and
        bit_count != 24 and bit_count != 32)
    {
        return error.Corrupt;
    }
    if (compression != 0) return error.NotSupported;
    if (bit_count == 1 or bit_count == 4 or bit_count == 8) {
        const max_colors = @as(u32, 1) << @as(u5, @intCast(bit_count));
        if (colors_used > max_colors) return error.Corrupt;
    }

    const width: u32 = @intCast(width_signed);
    const height: u32 = @intCast(height_signed >> 1);
    _ = try limits.check(width, height, .rgba8);

    const palette_count: u32 = if (bit_count <= 8)
        (if (colors_used == 0)
            @as(u32, 1) << @as(u5, @intCast(bit_count))
        else
            colors_used)
    else
        colors_used;
    const palette_bytes = @as(u64, palette_count) * 4;
    const data_len: u64 = data.len;
    if (palette_bytes > data_len - dib_header_len) return error.CutShort;

    const color_stride = ((@as(u64, width) * bit_count + 31) / 32) * 4;
    const mask_stride = ((@as(u64, width) + 31) / 32) * 4;
    const color_bytes = std.math.mul(u64, color_stride, height) catch return error.Corrupt;
    const mask_bytes = std.math.mul(u64, mask_stride, height) catch return error.Corrupt;
    const color_start = @as(u64, dib_header_len) + palette_bytes;
    if (color_bytes > data_len - color_start) return error.CutShort;
    const mask_start = color_start + color_bytes;
    if (mask_bytes > data_len - mask_start) return error.CutShort;

    var image = try Image.init(gpa, width, height, .rgba8, limits);
    errdefer image.deinit(gpa);

    const palette_start: usize = dib_header_len;
    const color_base: usize = @intCast(color_start);
    const mask_base: usize = @intCast(mask_start);
    const color_row_len: usize = @intCast(color_stride);
    const mask_row_len: usize = @intCast(mask_stride);
    var all_alpha_zero = true;

    for (0..@as(usize, height)) |y| {
        const source_y = height - 1 - @as(u32, @intCast(y));
        const color_row = data[color_base + @as(usize, source_y) * color_row_len ..][0..color_row_len];
        const mask_row = data[mask_base + @as(usize, source_y) * mask_row_len ..][0..mask_row_len];
        const out = image.row(@intCast(y));
        for (0..@as(usize, width)) |x| {
            var rgb: Rgb = .{ .r = 0, .g = 0, .b = 0 };
            var color_alpha: u8 = 255;
            switch (bit_count) {
                1 => {
                    const index = maskBit(color_row, x);
                    rgb = try paletteColor(data, palette_start, index, palette_count);
                },
                4 => {
                    const byte = color_row[x >> 1];
                    const index = if ((x & 1) == 0) byte >> 4 else byte & 0x0f;
                    rgb = try paletteColor(data, palette_start, index, palette_count);
                },
                8 => {
                    rgb = try paletteColor(data, palette_start, color_row[x], palette_count);
                },
                24 => {
                    const pos = x * 3;
                    rgb = .{ .r = color_row[pos + 2], .g = color_row[pos + 1], .b = color_row[pos] };
                },
                32 => {
                    const pos = x * 4;
                    rgb = .{ .r = color_row[pos + 2], .g = color_row[pos + 1], .b = color_row[pos] };
                    color_alpha = color_row[pos + 3];
                    if (color_alpha != 0) all_alpha_zero = false;
                },
                else => unreachable,
            }
            const alpha: u8 = if (bit_count == 32)
                color_alpha
            else if (maskBit(mask_row, x) == 1) 0 else 255;
            out[x * 4] = rgb.r;
            out[x * 4 + 1] = rgb.g;
            out[x * 4 + 2] = rgb.b;
            out[x * 4 + 3] = alpha;
        }
    }

    if (bit_count == 32 and all_alpha_zero) {
        for (0..@as(usize, height)) |y| {
            const source_y = height - 1 - @as(u32, @intCast(y));
            const mask_row = data[mask_base + @as(usize, source_y) * mask_row_len ..][0..mask_row_len];
            const out = image.row(@intCast(y));
            for (0..@as(usize, width)) |x| {
                out[x * 4 + 3] = if (maskBit(mask_row, x) == 1) 0 else 255;
            }
        }
    }
    return image;
}

/// Reads the image of entry `index` as `rgba8`.
pub fn decodeEntry(gpa: std.mem.Allocator, bytes: []const u8, index: u16, limits: core.Limits) core.Error!Image {
    const item = try entry(bytes, index);
    if (item.data == .png) return error.NotSupported;
    const start = @as(usize, item.offset);
    const len = @as(usize, item.size);
    return decodeDib(gpa, bytes[start..][0..len], limits);
}

/// Reads the largest entry as `rgba8`.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, limits: core.Limits) core.Error!Image {
    const entry_count = try count(bytes);
    const file_kind = try kind(bytes);
    var best_index: u16 = 0;
    var best_area: u64 = 0;
    var best_bit_count: u16 = 0;
    var index: u16 = 0;
    while (index < entry_count) : (index += 1) {
        const current = try entry(bytes, index);
        const area = @as(u64, current.width) * current.height;
        if (index == 0 or area > best_area or
            (area == best_area and file_kind == .icon and current.bit_count > best_bit_count))
        {
            best_index = index;
            best_area = area;
            best_bit_count = current.bit_count;
        }
    }
    return decodeEntry(gpa, bytes, best_index, limits);
}

/// Writes an ICO file with one entry for each image.
pub fn encode(gpa: std.mem.Allocator, images: []const Image) core.Error![]u8 {
    if (images.len == 0 or images.len > 65535) return error.NotSupported;
    var total: u64 = header_len + @as(u64, images.len) * dir_entry_len;
    for (images) |image| {
        if (image.format != .rgb8 and image.format != .rgba8) return error.NotSupported;
        if (image.width > 256 or image.height > 256) return error.NotSupported;
        if (image.width == 0 or image.height == 0) return error.Corrupt;
        const channels = image.format.bytes();
        const row_bytes = std.math.mul(usize, @as(usize, image.width), channels) catch return error.Corrupt;
        const pixel_bytes = std.math.mul(usize, image.stride, @as(usize, image.height)) catch return error.Corrupt;
        if (image.stride < row_bytes or image.pixels.len < pixel_bytes) return error.Corrupt;
        const color_bytes = @as(u64, image.width) * 4 * image.height;
        const mask_stride = ((@as(u64, image.width) + 31) / 32) * 4;
        const size = dib_header_len + color_bytes + mask_stride * image.height;
        total = std.math.add(u64, total, size) catch return error.OverLimit;
        if (total > 0xffff_ffff) return error.OverLimit;
    }

    const out = gpa.alloc(u8, @intCast(total)) catch return error.OutOfMemory;
    errdefer gpa.free(out);
    @memset(out, 0);

    const entry_count: u16 = @intCast(images.len);
    std.mem.writeInt(u16, out[0..2], 0, .little);
    std.mem.writeInt(u16, out[2..4], 1, .little);
    std.mem.writeInt(u16, out[4..6], entry_count, .little);

    var offset: u64 = header_len + @as(u64, entry_count) * dir_entry_len;
    for (images, 0..) |image, i| {
        const width = image.width;
        const height = image.height;
        const channels = image.format.bytes();
        const mask_stride_u64 = ((@as(u64, width) + 31) / 32) * 4;
        const color_bytes = @as(u64, width) * 4 * height;
        const mask_bytes = mask_stride_u64 * height;
        const size: u32 = @intCast(dib_header_len + color_bytes + mask_bytes);
        const pos = header_len + i * dir_entry_len;
        out[pos] = if (width == 256) 0 else @intCast(width);
        out[pos + 1] = if (height == 256) 0 else @intCast(height);
        out[pos + 2] = 0;
        out[pos + 3] = 0;
        std.mem.writeInt(u16, out[pos + 4 ..][0..2], 1, .little);
        std.mem.writeInt(u16, out[pos + 6 ..][0..2], 32, .little);
        std.mem.writeInt(u32, out[pos + 8 ..][0..4], size, .little);
        std.mem.writeInt(u32, out[pos + 12 ..][0..4], @intCast(offset), .little);

        const data_start: usize = @intCast(offset);
        std.mem.writeInt(u32, out[data_start..][0..4], dib_header_len, .little);
        std.mem.writeInt(u32, out[data_start + 4 ..][0..4], width, .little);
        std.mem.writeInt(u32, out[data_start + 8 ..][0..4], height * 2, .little);
        std.mem.writeInt(u16, out[data_start + 12 ..][0..2], 1, .little);
        std.mem.writeInt(u16, out[data_start + 14 ..][0..2], 32, .little);

        const color_start = data_start + dib_header_len;
        const mask_stride: usize = @intCast(mask_stride_u64);
        const mask_start = color_start + @as(usize, width) * 4 * @as(usize, height);
        for (0..@as(usize, height)) |y| {
            const source = image.row(@intCast(@as(usize, height) - 1 - y));
            const color_row = out[color_start + y * @as(usize, width) * 4 ..][0 .. @as(usize, width) * 4];
            const mask_row = out[mask_start + y * mask_stride ..][0..mask_stride];
            for (0..@as(usize, width)) |x| {
                const pixel = source[x * channels ..][0..channels];
                const alpha: u8 = if (channels == 4) pixel[3] else 255;
                color_row[x * 4] = pixel[2];
                color_row[x * 4 + 1] = pixel[1];
                color_row[x * 4 + 2] = pixel[0];
                color_row[x * 4 + 3] = alpha;
                if (alpha == 0) {
                    mask_row[x >> 3] |= @as(u8, 0x80) >> @as(u3, @intCast(x & 7));
                }
            }
        }
        offset += size;
    }
    return out;
}

const TestDib = struct {
    width: i32 = 1,
    height: i32 = 2,
    bit_count: u16 = 32,
    compression: u32 = 0,
    colors_used: u32 = 0,
    header_size: u32 = 40,
    palette: []const u8 = &.{},
    color: []const u8 = &.{},
    mask: []const u8 = &.{},
};

const TestEntry = struct {
    width: u8 = 0,
    height: u8 = 0,
    color_count: u8 = 0,
    reserved: u8 = 0,
    planes: u16 = 1,
    bit_count: u16 = 0,
    size: ?u32 = null,
    offset: ?u32 = null,
    dib: ?TestDib = null,
    data: []const u8 = &.{},
};

fn dibLen(dib: TestDib) usize {
    return 40 + dib.palette.len + dib.color.len + dib.mask.len;
}

fn writeDib(out: []u8, dib: TestDib) void {
    const len = dibLen(dib);
    @memset(out[0..len], 0);
    std.mem.writeInt(u32, out[0..4], dib.header_size, .little);
    std.mem.writeInt(i32, out[4..8], dib.width, .little);
    std.mem.writeInt(i32, out[8..12], dib.height, .little);
    std.mem.writeInt(u16, out[12..14], 1, .little);
    std.mem.writeInt(u16, out[14..16], dib.bit_count, .little);
    std.mem.writeInt(u32, out[16..20], dib.compression, .little);
    std.mem.writeInt(u32, out[32..36], dib.colors_used, .little);
    @memcpy(out[40..][0..dib.palette.len], dib.palette);
    @memcpy(out[40 + dib.palette.len ..][0..dib.color.len], dib.color);
    @memcpy(out[40 + dib.palette.len + dib.color.len ..][0..dib.mask.len], dib.mask);
}

fn makeFile(gpa: std.mem.Allocator, file_kind: Kind, specs: []const TestEntry) ![]u8 {
    var total: usize = 6 + 16 * specs.len;
    for (specs) |spec| {
        total += if (spec.dib) |dib| dibLen(dib) else spec.data.len;
    }
    const out = try gpa.alloc(u8, total);
    @memset(out, 0);
    std.mem.writeInt(u16, out[0..2], 0, .little);
    std.mem.writeInt(u16, out[2..4], if (file_kind == .icon) 1 else 2, .little);
    std.mem.writeInt(u16, out[4..6], @intCast(specs.len), .little);

    var offset: usize = 6 + 16 * specs.len;
    for (specs, 0..) |spec, i| {
        const data_len = if (spec.dib) |dib| dibLen(dib) else spec.data.len;
        const pos = 6 + i * 16;
        out[pos] = spec.width;
        out[pos + 1] = spec.height;
        out[pos + 2] = spec.color_count;
        out[pos + 3] = spec.reserved;
        std.mem.writeInt(u16, out[pos + 4 ..][0..2], spec.planes, .little);
        std.mem.writeInt(u16, out[pos + 6 ..][0..2], spec.bit_count, .little);
        const size = spec.size orelse @as(u32, @intCast(data_len));
        const entry_offset = spec.offset orelse @as(u32, @intCast(offset));
        std.mem.writeInt(u32, out[pos + 8 ..][0..4], size, .little);
        std.mem.writeInt(u32, out[pos + 12 ..][0..4], entry_offset, .little);
        if (spec.dib) |dib| {
            writeDib(out[offset..], dib);
        } else {
            @memcpy(out[offset..][0..spec.data.len], spec.data);
        }
        offset += data_len;
    }
    return out;
}

fn expectRgba(expected: []const u8, image: Image) !void {
    try std.testing.expectEqual(core.PixelFormat.rgba8, image.format);
    try std.testing.expectEqualSlices(u8, expected, image.pixels);
}

fn expectRoundTrip(source: Image, decoded: Image) !void {
    try std.testing.expectEqual(source.width, decoded.width);
    try std.testing.expectEqual(source.height, decoded.height);
    try std.testing.expectEqual(core.PixelFormat.rgba8, decoded.format);
    const channels = source.format.bytes();
    for (0..@as(usize, source.height)) |y| {
        const src = source.row(@intCast(y));
        const dst = decoded.row(@intCast(y));
        for (0..@as(usize, source.width)) |x| {
            const pixel = src[x * channels ..][0..channels];
            const alpha: u8 = if (channels == 4) pixel[3] else 255;
            const out = dst[x * 4 ..][0..4];
            try std.testing.expectEqual(alpha, out[3]);
            if (alpha != 0) {
                try std.testing.expectEqual(pixel[0], out[0]);
                try std.testing.expectEqual(pixel[1], out[1]);
                try std.testing.expectEqual(pixel[2], out[2]);
            }
        }
    }
}

test "ico: detect the header" {
    try std.testing.expect(detect(&.{ 0x00, 0x00, 0x01, 0x00, 0x01, 0x00 }));
    try std.testing.expect(detect(&.{ 0x00, 0x00, 0x02, 0x00, 0x01, 0x00 }));
    try std.testing.expect(!detect(&.{ 0x00, 0x00, 0x03, 0x00, 0x01, 0x00 }));
    try std.testing.expect(!detect(&.{ 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 }));
    try std.testing.expect(!detect(&.{ 0x01, 0x00, 0x01, 0x00, 0x01, 0x00 }));
}

test "ico: bit count 24 reads the color rows and the mask" {
    const gpa = std.testing.allocator;
    const dib = TestDib{
        .width = 2,
        .height = 4,
        .bit_count = 24,
        .color = &.{ 1, 2, 3, 4, 5, 6, 0, 0, 7, 8, 9, 10, 11, 12, 0, 0 },
        .mask = &.{ 0x40, 0, 0, 0, 0x80, 0, 0, 0 },
    };
    const file = try makeFile(gpa, .icon, &.{.{ .width = 2, .height = 2, .bit_count = 24, .dib = dib }});
    defer gpa.free(file);
    var image = try decodeEntry(gpa, file, 0, .{});
    defer image.deinit(gpa);
    try expectRgba(&.{ 9, 8, 7, 0, 12, 11, 10, 255, 3, 2, 1, 255, 6, 5, 4, 0 }, image);
}

test "ico: bit count 1 uses the high bit first" {
    const gpa = std.testing.allocator;
    const dib = TestDib{
        .width = 3,
        .height = 2,
        .bit_count = 1,
        .palette = &.{ 0, 0, 0, 0, 255, 255, 255, 0 },
        .color = &.{ 0xa0, 0, 0, 0 },
        .mask = &.{ 0, 0, 0, 0 },
    };
    const file = try makeFile(gpa, .icon, &.{.{ .width = 3, .height = 1, .bit_count = 1, .dib = dib }});
    defer gpa.free(file);
    var image = try decodeEntry(gpa, file, 0, .{});
    defer image.deinit(gpa);
    try expectRgba(&.{ 255, 255, 255, 255, 0, 0, 0, 255, 255, 255, 255, 255 }, image);
}

test "ico: bit count 4 uses the palette and checks the index" {
    const gpa = std.testing.allocator;
    const dib = TestDib{
        .width = 2,
        .height = 2,
        .bit_count = 4,
        .colors_used = 3,
        .palette = &.{ 0, 0, 0, 0, 10, 20, 30, 0, 40, 50, 60, 0 },
        .color = &.{ 0x12, 0, 0, 0 },
        .mask = &.{ 0, 0, 0, 0 },
    };
    const file = try makeFile(gpa, .icon, &.{.{ .width = 2, .height = 1, .bit_count = 4, .dib = dib }});
    defer gpa.free(file);
    var image = try decodeEntry(gpa, file, 0, .{});
    defer image.deinit(gpa);
    try expectRgba(&.{ 30, 20, 10, 255, 60, 50, 40, 255 }, image);

    var bad_dib = dib;
    bad_dib.color = &.{ 0x13, 0, 0, 0 };
    const bad_file = try makeFile(gpa, .icon, &.{.{ .width = 2, .height = 1, .bit_count = 4, .dib = bad_dib }});
    defer gpa.free(bad_file);
    try std.testing.expectError(error.Corrupt, decodeEntry(gpa, bad_file, 0, .{}));
}

test "ico: bit count 8 uses the palette and checks colors used" {
    const gpa = std.testing.allocator;
    const dib = TestDib{
        .width = 2,
        .height = 2,
        .bit_count = 8,
        .colors_used = 2,
        .palette = &.{ 1, 2, 3, 0, 4, 5, 6, 0 },
        .color = &.{ 0, 1, 0, 0 },
        .mask = &.{ 0, 0, 0, 0 },
    };
    const file = try makeFile(gpa, .icon, &.{.{ .width = 2, .height = 1, .bit_count = 8, .dib = dib }});
    defer gpa.free(file);
    var image = try decodeEntry(gpa, file, 0, .{});
    defer image.deinit(gpa);
    try expectRgba(&.{ 3, 2, 1, 255, 6, 5, 4, 255 }, image);

    var bad_dib = dib;
    bad_dib.colors_used = 257;
    const bad_file = try makeFile(gpa, .icon, &.{.{ .width = 2, .height = 1, .bit_count = 8, .dib = bad_dib }});
    defer gpa.free(bad_file);
    try std.testing.expectError(error.Corrupt, decodeEntry(gpa, bad_file, 0, .{}));
}

test "ico: bit count 32 reads alpha from the color or the mask" {
    const gpa = std.testing.allocator;
    const dib = TestDib{
        .width = 1,
        .height = 2,
        .bit_count = 32,
        .color = &.{ 10, 20, 30, 0 },
        .mask = &.{ 0x00, 0, 0, 0 },
    };
    const file = try makeFile(gpa, .icon, &.{.{ .width = 1, .height = 1, .bit_count = 32, .dib = dib }});
    defer gpa.free(file);
    var image = try decodeEntry(gpa, file, 0, .{});
    defer image.deinit(gpa);
    try expectRgba(&.{ 30, 20, 10, 255 }, image);

    var alpha_dib = dib;
    alpha_dib.color = &.{ 10, 20, 30, 128 };
    alpha_dib.mask = &.{ 0x80, 0, 0, 0 };
    const alpha_file = try makeFile(gpa, .icon, &.{.{ .width = 1, .height = 1, .bit_count = 32, .dib = alpha_dib }});
    defer gpa.free(alpha_file);
    var alpha_image = try decodeEntry(gpa, alpha_file, 0, .{});
    defer alpha_image.deinit(gpa);
    try expectRgba(&.{ 30, 20, 10, 128 }, alpha_image);
}

test "ico: a cursor gives its hot spot" {
    const gpa = std.testing.allocator;
    const dib = TestDib{
        .width = 2,
        .height = 2,
        .bit_count = 32,
        .color = &.{ 1, 2, 3, 4, 5, 6, 7, 8 },
        .mask = &.{ 0, 0, 0, 0 },
    };
    const file = try makeFile(gpa, .cursor, &.{.{
        .width = 2,
        .height = 1,
        .planes = 3,
        .bit_count = 7,
        .dib = dib,
    }});
    defer gpa.free(file);
    try std.testing.expectEqual(Kind.cursor, try kind(file));
    const item = try entry(file, 0);
    try std.testing.expectEqual(@as(u16, 0), item.bit_count);
    try std.testing.expect(item.hotspot != null);
    try std.testing.expectEqual(@as(u16, 3), item.hotspot.?.x);
    try std.testing.expectEqual(@as(u16, 7), item.hotspot.?.y);
}

test "ico: decode picks the largest entry" {
    const gpa = std.testing.allocator;
    var buf: [4096]u8 = @splat(0);
    const small = TestDib{
        .width = 16,
        .height = 32,
        .bit_count = 32,
        .color = buf[0..1024],
        .mask = buf[0..64],
    };
    const large = TestDib{
        .width = 32,
        .height = 64,
        .bit_count = 32,
        .color = buf[0..4096],
        .mask = buf[0..128],
    };
    const file = try makeFile(gpa, .icon, &.{
        .{ .width = 16, .height = 16, .bit_count = 32, .dib = small },
        .{ .width = 32, .height = 32, .bit_count = 32, .dib = large },
    });
    defer gpa.free(file);
    var image = try decode(gpa, file, .{});
    defer image.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 32), image.width);
    try std.testing.expectEqual(@as(u32, 32), image.height);
}

test "ico: a zero width or height byte means 256" {
    const gpa = std.testing.allocator;
    const buf = try gpa.alloc(u8, 270336);
    defer gpa.free(buf);
    @memset(buf, 0);
    const medium = TestDib{
        .width = 48,
        .height = 96,
        .bit_count = 32,
        .color = buf[0..9216],
        .mask = buf[0..384],
    };
    const large = TestDib{
        .width = 256,
        .height = 512,
        .bit_count = 32,
        .color = buf[0..262144],
        .mask = buf[0..8192],
    };
    const file = try makeFile(gpa, .icon, &.{
        .{ .width = 48, .height = 48, .bit_count = 32, .dib = medium },
        .{ .width = 0, .height = 0, .bit_count = 32, .dib = large },
    });
    defer gpa.free(file);
    var image = try decode(gpa, file, .{});
    defer image.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 256), image.width);
    try std.testing.expectEqual(@as(u32, 256), image.height);
}

test "ico: a tie picks the larger bit count" {
    const gpa = std.testing.allocator;
    var color8: [256]u8 = @splat(0);
    var mask8: [64]u8 = @splat(0);
    var color32: [1024]u8 = @splat(0);
    var mask32: [64]u8 = @splat(0);
    color32[0] = 1;
    color32[1] = 2;
    color32[2] = 3;
    color32[3] = 255;
    const low = TestDib{
        .width = 16,
        .height = 32,
        .bit_count = 8,
        .colors_used = 1,
        .palette = &.{ 9, 8, 7, 0 },
        .color = &color8,
        .mask = &mask8,
    };
    const high = TestDib{
        .width = 16,
        .height = 32,
        .bit_count = 32,
        .color = &color32,
        .mask = &mask32,
    };
    const file = try makeFile(gpa, .icon, &.{
        .{ .width = 16, .height = 16, .bit_count = 8, .dib = low },
        .{ .width = 16, .height = 16, .bit_count = 32, .dib = high },
    });
    defer gpa.free(file);
    var image = try decode(gpa, file, .{});
    defer image.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 255 }, image.pixels[15 * 16 * 4 ..][0..4]);
}

test "ico: a tie with equal bit counts picks the first entry" {
    const gpa = std.testing.allocator;
    var first_color: [1024]u8 = @splat(0);
    var second_color: [1024]u8 = @splat(0);
    var mask: [64]u8 = @splat(0);
    first_color[0] = 1;
    first_color[1] = 2;
    first_color[2] = 3;
    first_color[3] = 255;
    second_color[0] = 4;
    second_color[1] = 5;
    second_color[2] = 6;
    second_color[3] = 255;
    const first = TestDib{ .width = 16, .height = 32, .bit_count = 32, .color = &first_color, .mask = &mask };
    const second = TestDib{ .width = 16, .height = 32, .bit_count = 32, .color = &second_color, .mask = &mask };
    const file = try makeFile(gpa, .icon, &.{
        .{ .width = 16, .height = 16, .bit_count = 32, .dib = first },
        .{ .width = 16, .height = 16, .bit_count = 32, .dib = second },
    });
    defer gpa.free(file);
    var image = try decode(gpa, file, .{});
    defer image.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 255 }, image.pixels[15 * 16 * 4 ..][0..4]);
}

test "ico: a PNG entry is known and not supported" {
    const gpa = std.testing.allocator;
    const file = try makeFile(gpa, .icon, &.{.{
        .width = 1,
        .height = 1,
        .bit_count = 32,
        .data = &png_signature,
    }});
    defer gpa.free(file);
    const item = try entry(file, 0);
    try std.testing.expectEqual(Data.png, item.data);
    try std.testing.expectError(error.NotSupported, decodeEntry(gpa, file, 0, .{}));
    try std.testing.expectError(error.NotSupported, decode(gpa, file, .{}));
}

test "ico: a short header is cut short" {
    const gpa = std.testing.allocator;
    const bytes = [_]u8{ 0, 0, 1, 0, 1, 0 };
    for (0..6) |len| {
        try std.testing.expectError(error.CutShort, kind(bytes[0..len]));
        try std.testing.expectError(error.CutShort, count(bytes[0..len]));
        try std.testing.expectError(error.CutShort, entry(bytes[0..len], 0));
        try std.testing.expectError(error.CutShort, decode(gpa, bytes[0..len], .{}));
    }
}

test "ico: a bad header is not this format" {
    const gpa = std.testing.allocator;
    const dib = TestDib{
        .width = 1,
        .height = 2,
        .bit_count = 32,
        .color = &.{ 1, 2, 3, 4 },
        .mask = &.{ 0, 0, 0, 0 },
    };
    const file = try makeFile(gpa, .icon, &.{.{ .width = 1, .height = 1, .bit_count = 32, .dib = dib }});
    defer gpa.free(file);

    file[0] = 1;
    try std.testing.expect(!detect(file));
    try std.testing.expectError(error.NotThisFormat, kind(file));
    try std.testing.expectError(error.NotThisFormat, count(file));
    try std.testing.expectError(error.NotThisFormat, entry(file, 0));
    try std.testing.expectError(error.NotThisFormat, decode(gpa, file, .{}));
    file[0] = 0;

    std.mem.writeInt(u16, file[2..4], 3, .little);
    try std.testing.expect(!detect(file));
    try std.testing.expectError(error.NotThisFormat, kind(file));
    try std.testing.expectError(error.NotThisFormat, decode(gpa, file, .{}));
    std.mem.writeInt(u16, file[2..4], 1, .little);

    std.mem.writeInt(u16, file[4..6], 0, .little);
    try std.testing.expect(!detect(file));
    try std.testing.expectError(error.NotThisFormat, kind(file));
    try std.testing.expectError(error.NotThisFormat, count(file));
    try std.testing.expectError(error.NotThisFormat, entry(file, 0));
    try std.testing.expectError(error.NotThisFormat, decode(gpa, file, .{}));
}

test "ico: a bad index is corrupt" {
    const gpa = std.testing.allocator;
    const file = try makeFile(gpa, .icon, &.{.{ .data = &png_signature }});
    defer gpa.free(file);
    try std.testing.expectError(error.Corrupt, entry(file, 1));
}

test "ico: a directory past the data is cut short" {
    const gpa = std.testing.allocator;
    const file = try makeFile(gpa, .icon, &.{
        .{ .data = &png_signature },
        .{ .data = &png_signature },
    });
    defer gpa.free(file);
    const short = file[0 .. 6 + 16];
    try std.testing.expectError(error.CutShort, entry(short, 0));
    try std.testing.expectError(error.CutShort, entry(short, 1));
    try std.testing.expectError(error.CutShort, decode(gpa, short, .{}));
}

test "ico: entry data past the file is cut short" {
    const gpa = std.testing.allocator;
    const past = try makeFile(gpa, .icon, &.{
        .{ .offset = 100, .data = &png_signature },
    });
    defer gpa.free(past);
    try std.testing.expectError(error.CutShort, entry(past, 0));

    const overflow = try makeFile(gpa, .icon, &.{
        .{ .offset = 0xffff_ffff, .size = 2, .data = &png_signature },
    });
    defer gpa.free(overflow);
    try std.testing.expectError(error.CutShort, entry(overflow, 0));

    const huge = try makeFile(gpa, .icon, &.{
        .{ .offset = 0xffff_ffff, .size = 0xffff_ffff, .data = &png_signature },
    });
    defer gpa.free(huge);
    try std.testing.expectError(error.CutShort, entry(huge, 0));
}

test "ico: an entry size under 8 is corrupt" {
    const gpa = std.testing.allocator;
    const file = try makeFile(gpa, .icon, &.{
        .{ .size = 7, .data = &png_signature },
    });
    defer gpa.free(file);
    try std.testing.expectError(error.Corrupt, entry(file, 0));
}

test "ico: a DIB header size other than 40 is not supported" {
    const gpa = std.testing.allocator;
    const dib = TestDib{
        .width = 1,
        .height = 2,
        .bit_count = 32,
        .header_size = 41,
        .color = &.{ 1, 2, 3, 4 },
        .mask = &.{ 0, 0, 0, 0 },
    };
    const file = try makeFile(gpa, .icon, &.{.{ .width = 1, .height = 1, .bit_count = 32, .dib = dib }});
    defer gpa.free(file);
    try std.testing.expectError(error.NotSupported, decodeEntry(gpa, file, 0, .{}));
}

test "ico: a DIB width not positive is corrupt" {
    const gpa = std.testing.allocator;
    for ([_]i32{ 0, -1 }) |bad_width| {
        const dib = TestDib{ .width = bad_width, .height = 2, .bit_count = 32 };
        const file = try makeFile(gpa, .icon, &.{.{ .width = 1, .height = 1, .bit_count = 32, .dib = dib }});
        defer gpa.free(file);
        try std.testing.expectError(error.Corrupt, decodeEntry(gpa, file, 0, .{}));
    }
}

test "ico: a DIB height not positive and even is corrupt" {
    const gpa = std.testing.allocator;
    for ([_]i32{ 0, -2, 3 }) |bad_height| {
        const dib = TestDib{ .width = 1, .height = bad_height, .bit_count = 32 };
        const file = try makeFile(gpa, .icon, &.{.{ .width = 1, .height = 1, .bit_count = 32, .dib = dib }});
        defer gpa.free(file);
        try std.testing.expectError(error.Corrupt, decodeEntry(gpa, file, 0, .{}));
    }
}

test "ico: DIB bit count 16 is not supported and other counts are corrupt" {
    const gpa = std.testing.allocator;
    const sixteen = TestDib{ .width = 1, .height = 2, .bit_count = 16 };
    const file16 = try makeFile(gpa, .icon, &.{.{ .width = 1, .height = 1, .bit_count = 16, .dib = sixteen }});
    defer gpa.free(file16);
    try std.testing.expectError(error.NotSupported, decodeEntry(gpa, file16, 0, .{}));

    for ([_]u16{ 0, 2, 33 }) |bad_count| {
        const dib = TestDib{ .width = 1, .height = 2, .bit_count = bad_count };
        const file = try makeFile(gpa, .icon, &.{.{ .width = 1, .height = 1, .bit_count = bad_count, .dib = dib }});
        defer gpa.free(file);
        try std.testing.expectError(error.Corrupt, decodeEntry(gpa, file, 0, .{}));
    }
}

test "ico: DIB compression is not supported" {
    const gpa = std.testing.allocator;
    const dib = TestDib{ .width = 1, .height = 2, .bit_count = 32, .compression = 1 };
    const file = try makeFile(gpa, .icon, &.{.{ .width = 1, .height = 1, .bit_count = 32, .dib = dib }});
    defer gpa.free(file);
    try std.testing.expectError(error.NotSupported, decodeEntry(gpa, file, 0, .{}));
}

test "ico: DIB colors used over the bit count is corrupt" {
    const gpa = std.testing.allocator;
    const dib = TestDib{ .width = 1, .height = 2, .bit_count = 1, .colors_used = 3 };
    const file = try makeFile(gpa, .icon, &.{.{ .width = 1, .height = 1, .bit_count = 1, .dib = dib }});
    defer gpa.free(file);
    try std.testing.expectError(error.Corrupt, decodeEntry(gpa, file, 0, .{}));
}

test "ico: a cut at each byte of a 24-bit file is cut short" {
    const gpa = std.testing.allocator;
    const dib = TestDib{
        .width = 2,
        .height = 4,
        .bit_count = 24,
        .color = &.{ 1, 2, 3, 4, 5, 6, 0, 0, 7, 8, 9, 10, 11, 12, 0, 0 },
        .mask = &.{ 0x40, 0, 0, 0, 0x80, 0, 0, 0 },
    };
    const file = try makeFile(gpa, .icon, &.{.{ .width = 2, .height = 2, .bit_count = 24, .dib = dib }});
    defer gpa.free(file);
    for (0..file.len) |len| {
        try std.testing.expectError(error.CutShort, decodeEntry(gpa, file[0..len], 0, .{}));
    }
    var image = try decodeEntry(gpa, file, 0, .{});
    defer image.deinit(gpa);
    try expectRgba(&.{ 9, 8, 7, 0, 12, 11, 10, 255, 3, 2, 1, 255, 6, 5, 4, 0 }, image);
}

test "ico: the limits apply before the pixels are allocated" {
    const gpa = std.testing.allocator;
    const color = try gpa.alloc(u8, 360000);
    defer gpa.free(color);
    @memset(color, 0);
    const mask = try gpa.alloc(u8, 12000);
    defer gpa.free(mask);
    @memset(mask, 0);
    const dib = TestDib{
        .width = 300,
        .height = 600,
        .bit_count = 32,
        .color = color,
        .mask = mask,
    };
    const file = try makeFile(gpa, .icon, &.{.{ .width = 0, .height = 0, .bit_count = 32, .dib = dib }});
    defer gpa.free(file);
    const limits: core.Limits = .{ .max_pixels = 1000 };
    try std.testing.expectError(error.OverLimit, decodeEntry(std.testing.failing_allocator, file, 0, limits));
    try std.testing.expectError(error.OverLimit, decode(std.testing.failing_allocator, file, limits));
}

test "ico: encode and decode round trip" {
    const gpa = std.testing.allocator;
    var rgb = try Image.init(gpa, 1, 1, .rgb8, .{});
    defer rgb.deinit(gpa);
    const rgb_data = [_]u8{ 10, 20, 30 };
    @memcpy(rgb.row(0), &rgb_data);

    var rgba = try Image.init(gpa, 3, 2, .rgba8, .{});
    defer rgba.deinit(gpa);
    const data = [_]u8{
        255, 0,  0,  255, 0,  255, 0,  0,   0,  0,  255, 128,
        10,  20, 30, 0,   40, 50,  60, 255, 70, 80, 90,  1,
    };
    @memcpy(rgba.pixels, &data);

    var wide = try Image.init(gpa, 256, 1, .rgba8, .{});
    defer wide.deinit(gpa);
    for (0..256) |x| {
        const pixel = wide.row(0)[x * 4 ..][0..4];
        const value: u8 = @intCast(x);
        pixel[0] = value;
        pixel[1] = @intCast(255 - x);
        pixel[2] = @intCast((x * 3) % 256);
        pixel[3] = if (x % 9 == 0) 0 else value;
    }

    const images = [_]Image{ rgb, rgba, wide };
    const encoded = try encode(gpa, &images);
    defer gpa.free(encoded);
    for (0..images.len) |i| {
        var decoded = try decodeEntry(gpa, encoded, @intCast(i), .{});
        defer decoded.deinit(gpa);
        try expectRoundTrip(images[i], decoded);
    }
}

test "ico: encode writes one 32-bit entry" {
    const gpa = std.testing.allocator;
    var image = try Image.init(gpa, 1, 1, .rgba8, .{});
    defer image.deinit(gpa);
    const data = [_]u8{ 1, 2, 3, 4 };
    @memcpy(image.pixels, &data);
    const encoded = try encode(gpa, &.{image});
    defer gpa.free(encoded);
    try std.testing.expectEqual(@as(usize, 70), encoded.len);
    try std.testing.expectEqual(@as(u32, 48), std.mem.readInt(u32, encoded[14..18], .little));
    try std.testing.expectEqual(@as(u32, 22), std.mem.readInt(u32, encoded[18..22], .little));
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 4 }, encoded[62..66]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, encoded[66..70]);
}

test "ico: encode refuses an empty list, other formats, and large images" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.NotSupported, encode(gpa, &[_]Image{}));
    var gray = try Image.init(gpa, 1, 1, .gray8, .{});
    defer gray.deinit(gpa);
    try std.testing.expectError(error.NotSupported, encode(gpa, &.{gray}));
    var wide = try Image.init(gpa, 257, 1, .rgba8, .{});
    defer wide.deinit(gpa);
    try std.testing.expectError(error.NotSupported, encode(gpa, &.{wide}));
}

test "ico: an entry size cut at each byte of the DIB is cut short" {
    const gpa = std.testing.allocator;
    const dib = TestDib{
        .width = 3,
        .height = 2,
        .bit_count = 4,
        .colors_used = 2,
        .palette = &.{ 1, 2, 3, 0, 4, 5, 6, 0 },
        .color = &.{ 0x01, 0x00, 0, 0 },
        .mask = &.{ 0x20, 0, 0, 0 },
    };
    const file = try makeFile(gpa, .icon, &.{.{ .width = 3, .height = 1, .bit_count = 4, .dib = dib }});
    defer gpa.free(file);
    var image = try decodeEntry(gpa, file, 0, .{});
    defer image.deinit(gpa);
    try expectRgba(&.{ 3, 2, 1, 255, 6, 5, 4, 255, 3, 2, 1, 0 }, image);
    for (8..dibLen(dib)) |size| {
        std.mem.writeInt(u32, file[14..18], @intCast(size), .little);
        try std.testing.expectError(error.CutShort, decodeEntry(gpa, file, 0, .{}));
    }
}

test "ico: mutated files give an image or an error" {
    const gpa = std.testing.allocator;
    const seeds = [_][]u8{
        try makeFile(gpa, .icon, &.{.{ .width = 3, .height = 1, .bit_count = 4, .dib = .{
            .width = 3,
            .height = 2,
            .bit_count = 4,
            .colors_used = 2,
            .palette = &.{ 1, 2, 3, 0, 4, 5, 6, 0 },
            .color = &.{ 0x01, 0x00, 0, 0 },
            .mask = &.{ 0x20, 0, 0, 0 },
        } }}),
        try makeFile(gpa, .cursor, &.{
            .{ .width = 2, .height = 1, .dib = .{
                .width = 2,
                .height = 2,
                .bit_count = 1,
                .palette = &.{ 0, 0, 0, 0, 255, 255, 255, 0 },
                .color = &.{ 0x40, 0, 0, 0 },
                .mask = &.{ 0x80, 0, 0, 0 },
            } },
            .{ .width = 1, .height = 1, .dib = .{
                .width = 1,
                .height = 2,
                .bit_count = 32,
                .color = &.{ 1, 2, 3, 0 },
                .mask = &.{ 0x80, 0, 0, 0 },
            } },
        }),
    };
    defer for (seeds) |seed| gpa.free(seed);
    var prng = std.Random.DefaultPrng.init(0x1c0);
    const random = prng.random();
    var buf: [256]u8 = undefined;
    for (seeds) |seed| {
        for (0..5000) |_| {
            const len = seed.len;
            @memcpy(buf[0..len], seed);
            const flips = random.uintLessThan(usize, 4) + 1;
            for (0..flips) |_| buf[random.uintLessThan(usize, len)] = random.int(u8);
            const cut = if (random.boolean()) len else random.uintLessThan(usize, len + 1);
            if (decode(gpa, buf[0..cut], .{ .max_pixels = 1 << 20 })) |image| {
                var img = image;
                img.deinit(gpa);
            } else |_| {}
            if (decodeEntry(gpa, buf[0..cut], 1, .{ .max_pixels = 1 << 20 })) |image| {
                var img = image;
                img.deinit(gpa);
            } else |_| {}
        }
    }
}
