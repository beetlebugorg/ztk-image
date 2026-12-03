//! The reader and the writer of the BMP format. The decoder reads the
//! file header, the info header of 12 to 124 bytes, the color masks, and
//! the palette, then the rows. The rows are 1, 4, 8, 16, 24, or 32 bits,
//! and go from the bottom up or from the top down. The decoder reads
//! BI_RGB, BI_BITFIELDS, BI_RLE8, and BI_RLE4. The encoder writes RGB 8 as
//! 24 bits, RGBA 8 as 32 bits with masks, and gray 8 with a gray palette.
// SPDX-License-Identifier: MIT

const std = @import("std");
const core = @import("../core/core.zig");
const Image = @import("../core/image.zig").Image;

const file_header_len = 14;

const Compression = enum(u32) {
    rgb = 0,
    rle8 = 1,
    rle4 = 2,
    bitfields = 3,
    _,
};

/// True when the bytes start with the BMP magic.
pub fn detect(bytes: []const u8) bool {
    return bytes.len >= 2 and bytes[0] == 'B' and bytes[1] == 'M';
}

fn readU16(bytes: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, bytes[at..][0..2], .little);
}

fn readU32(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

fn readI32(bytes: []const u8, at: usize) i32 {
    return std.mem.readInt(i32, bytes[at..][0..4], .little);
}

const Mask = struct {
    shift: u5,
    bits: u6,
    max: u32,

    fn component(self: Mask, pixel: u32) u8 {
        if (self.bits == 0) return 0;
        const v = (pixel >> self.shift) & self.max;
        return @intCast((@as(u64, v) * 255) / self.max);
    }
};

fn maskFrom(mask: u32, bpp: u16) core.Error!Mask {
    if (mask == 0) return .{ .shift = 0, .bits = 0, .max = 0 };
    if (bpp < 32 and (mask >> @intCast(bpp)) != 0) return error.Corrupt;
    const shift: u5 = @intCast(@ctz(mask));
    const shifted = mask >> shift;
    const bits: u6 = @intCast(@ctz(~shifted));
    if (bits == 0 or bits > 32) return error.Corrupt;
    if (bits < 32 and (shifted >> @intCast(bits)) != 0) return error.Corrupt;
    const max: u32 = if (bits == 32) 0xffffffff else (@as(u32, 1) << @intCast(bits)) - 1;
    return .{ .shift = shift, .bits = bits, .max = max };
}

const Header = struct {
    width: u32,
    height: u32,
    top_down: bool,
    bpp: u16,
    compression: Compression,
    colors_used: u32,
    image_size: u32,
    file_size: u32,
    pixel_offset: u32,
    palette_start: usize,
    palette_count: u32,
    palette_entry: usize,
    red: Mask,
    green: Mask,
    blue: Mask,
    alpha: Mask,
};

fn loadPalette(h: Header, bytes: []const u8, palette: *[256][3]u8) void {
    @memset(palette, .{ 0, 0, 0 });
    var i: usize = 0;
    while (i < h.palette_count) : (i += 1) {
        const at = h.palette_start + i * h.palette_entry;
        palette[i] = .{ bytes[at + 2], bytes[at + 1], bytes[at] };
    }
}

fn putPixel(dest: []u8, x: u32, format: core.PixelFormat, r: u8, g: u8, b: u8, a: u8) void {
    const at = @as(usize, x) * format.bytes();
    dest[at] = r;
    dest[at + 1] = g;
    dest[at + 2] = b;
    if (format == .rgba8) dest[at + 3] = a;
}

fn decodeRow(h: Header, format: core.PixelFormat, palette: *const [256][3]u8, src: []const u8, dest: []u8) void {
    var x: u32 = 0;
    while (x < h.width) : (x += 1) {
        switch (h.bpp) {
            1 => {
                const byte = src[x >> 3];
                const index = (byte >> @as(u3, @intCast(7 - (x & 7)))) & 1;
                const p = palette[index];
                putPixel(dest, x, format, p[0], p[1], p[2], 255);
            },
            4 => {
                const byte = src[x >> 1];
                const index = if (x & 1 == 0) byte >> 4 else byte & 0x0f;
                const p = palette[index];
                putPixel(dest, x, format, p[0], p[1], p[2], 255);
            },
            8 => {
                const p = palette[src[x]];
                putPixel(dest, x, format, p[0], p[1], p[2], 255);
            },
            16 => {
                const pixel = readU16(src, @as(usize, x) * 2);
                const r = h.red.component(pixel);
                const g = h.green.component(pixel);
                const b = h.blue.component(pixel);
                const a = if (format == .rgba8) h.alpha.component(pixel) else 255;
                putPixel(dest, x, format, r, g, b, a);
            },
            24 => {
                const at = @as(usize, x) * 3;
                putPixel(dest, x, format, src[at + 2], src[at + 1], src[at], 255);
            },
            else => {
                const at = @as(usize, x) * 4;
                if (h.compression == .rgb and h.red.bits == 0 and h.green.bits == 0 and h.blue.bits == 0) {
                    const pixel = readU32(src, at);
                    const a = if (format == .rgba8) h.alpha.component(pixel) else 255;
                    putPixel(dest, x, format, src[at + 2], src[at + 1], src[at], a);
                } else {
                    const pixel = readU32(src, at);
                    const r = h.red.component(pixel);
                    const g = h.green.component(pixel);
                    const b = h.blue.component(pixel);
                    const a = if (format == .rgba8) h.alpha.component(pixel) else 255;
                    putPixel(dest, x, format, r, g, b, a);
                }
            },
        }
    }
}

fn decodeUncompressed(gpa: std.mem.Allocator, bytes: []const u8, h: Header, limits: core.Limits) core.Error!Image {
    const format: core.PixelFormat = if (h.alpha.bits != 0 and (h.bpp == 16 or h.bpp == 32)) .rgba8 else .rgb8;
    _ = try limits.check(h.width, h.height, format);
    const stride = ((@as(u64, h.width) * h.bpp + 31) / 32) * 4;
    const total = std.math.mul(u64, stride, h.height) catch return error.OverLimit;
    if (total > bytes.len - @as(usize, h.pixel_offset)) return error.CutShort;
    if (h.file_size != 0 and total > h.file_size - h.pixel_offset) return error.Corrupt;

    var img = try Image.init(gpa, h.width, h.height, format, limits);
    errdefer img.deinit(gpa);

    var palette: [256][3]u8 = undefined;
    loadPalette(h, bytes, &palette);

    var y: u32 = 0;
    while (y < h.height) : (y += 1) {
        const source_row = if (h.top_down) y else h.height - 1 - y;
        const start = @as(usize, h.pixel_offset) + @as(usize, source_row) * @as(usize, @intCast(stride));
        const src = bytes[start..][0..@as(usize, @intCast(stride))];
        decodeRow(h, format, &palette, src, img.row(y));
    }
    return img;
}

fn parseHeader(bytes: []const u8) core.Error!Header {
    if (!detect(bytes)) return error.NotThisFormat;
    if (bytes.len < file_header_len) return error.CutShort;
    if (bytes.len < file_header_len + 4) return error.CutShort;
    const dib_size = readU32(bytes, file_header_len);
    const known = switch (dib_size) {
        12, 40, 52, 56, 108, 124 => true,
        else => false,
    };
    if (!known) return error.NotSupported;
    const header_end = file_header_len + @as(usize, dib_size);
    if (bytes.len < header_end) return error.CutShort;
    const declared_size = readU32(bytes, 2);
    if (declared_size != 0) {
        if (declared_size > bytes.len) return error.CutShort;
        if (declared_size < header_end) return error.Corrupt;
    }

    var h: Header = undefined;
    h.file_size = declared_size;
    h.pixel_offset = readU32(bytes, 10);
    h.image_size = 0;
    h.colors_used = 0;
    h.compression = .rgb;
    h.top_down = false;
    h.red = .{ .shift = 0, .bits = 0, .max = 0 };
    h.green = h.red;
    h.blue = h.red;
    h.alpha = h.red;

    if (dib_size == 12) {
        h.width = readU16(bytes, 18);
        h.height = readU16(bytes, 20);
        if (readU16(bytes, 22) != 1) return error.Corrupt;
        h.bpp = readU16(bytes, 24);
        h.palette_entry = 3;
    } else {
        const width = readI32(bytes, 18);
        const height = readI32(bytes, 22);
        if (width <= 0) return error.Corrupt;
        if (height == 0 or height == std.math.minInt(i32)) return error.Corrupt;
        h.width = @intCast(width);
        h.top_down = height < 0;
        h.height = @intCast(if (height < 0) -@as(i64, height) else @as(i64, height));
        if (readU16(bytes, 26) != 1) return error.Corrupt;
        h.bpp = readU16(bytes, 28);
        h.compression = @fromBackingInt(@intCast(readU32(bytes, 30)));
        h.image_size = readU32(bytes, 34);
        h.colors_used = readU32(bytes, 46);
        h.palette_entry = 4;
        if (dib_size >= 52) {
            h.red = try maskFrom(readU32(bytes, 54), h.bpp);
            h.green = try maskFrom(readU32(bytes, 58), h.bpp);
            h.blue = try maskFrom(readU32(bytes, 62), h.bpp);
        }
        if (dib_size >= 56) {
            h.alpha = try maskFrom(readU32(bytes, 66), h.bpp);
        }
        if (dib_size == 124) {
            const profile_data = readU32(bytes, 126);
            const profile_size = readU32(bytes, 130);
            if (profile_size != 0) {
                if (profile_data < dib_size) return error.Corrupt;
                const end = @as(u64, file_header_len) + profile_data + profile_size;
                if (end > bytes.len) return error.CutShort;
                if (declared_size != 0 and end > declared_size) return error.Corrupt;
            }
        }
    }

    if (h.width == 0 or h.height == 0) return error.Corrupt;
    switch (h.compression) {
        .rgb, .rle8, .rle4, .bitfields => {},
        _ => return error.NotSupported,
    }
    switch (h.bpp) {
        1 => if (h.compression != .rgb) return error.Corrupt,
        4 => if (h.compression != .rgb and h.compression != .rle4) return error.Corrupt,
        8 => if (h.compression != .rgb and h.compression != .rle8) return error.Corrupt,
        24 => if (h.compression != .rgb) return error.Corrupt,
        16, 32 => if (h.compression != .rgb and h.compression != .bitfields) return error.Corrupt,
        else => return error.Corrupt,
    }
    if (h.compression == .rle8 and h.bpp != 8) return error.Corrupt;
    if (h.compression == .rle4 and h.bpp != 4) return error.Corrupt;
    if (h.compression == .bitfields and h.bpp != 16 and h.bpp != 32) return error.Corrupt;
    if (h.top_down and h.compression != .rgb and h.compression != .bitfields) return error.Corrupt;

    h.palette_start = header_end;
    h.palette_count = 0;
    if (h.bpp <= 8) {
        const full: u32 = @as(u32, 1) << @intCast(h.bpp);
        h.palette_count = if (h.colors_used == 0) full else h.colors_used;
        if (h.palette_count > full) return error.Corrupt;
    }

    if (h.compression == .bitfields and dib_size == 40) {
        const mask_end = file_header_len + 40 + 12;
        if (bytes.len < mask_end) return error.CutShort;
        if (h.pixel_offset < mask_end) return error.Corrupt;
        h.red = try maskFrom(readU32(bytes, 54), h.bpp);
        h.green = try maskFrom(readU32(bytes, 58), h.bpp);
        h.blue = try maskFrom(readU32(bytes, 62), h.bpp);
    }

    if (h.bpp == 16 and h.compression == .rgb) {
        h.red = try maskFrom(0x7c00, 16);
        h.green = try maskFrom(0x03e0, 16);
        h.blue = try maskFrom(0x001f, 16);
    }
    if (h.bpp == 16 and h.compression == .bitfields and h.red.bits == 0 and h.green.bits == 0 and h.blue.bits == 0) {
        return error.Corrupt;
    }
    if (h.bpp == 32 and h.compression == .bitfields and h.red.bits == 0 and h.green.bits == 0 and h.blue.bits == 0) {
        return error.Corrupt;
    }

    if (h.pixel_offset < header_end) return error.Corrupt;
    if (h.pixel_offset > bytes.len) return error.CutShort;
    if (h.file_size != 0 and h.pixel_offset > h.file_size) return error.Corrupt;
    if (h.image_size != 0) {
        const end = @as(u64, h.pixel_offset) + h.image_size;
        if (end > bytes.len) return error.CutShort;
        if (h.file_size != 0 and end > h.file_size) return error.Corrupt;
    }
    if (h.palette_count != 0) {
        const end = h.palette_start + @as(usize, h.palette_count) * h.palette_entry;
        if (end > bytes.len) return error.CutShort;
        if (end > h.pixel_offset) return error.Corrupt;
    }
    return h;
}

fn rlePixel(palette: *const [256][3]u8, dest: []u8, x: u32, index: u8) void {
    const p = palette[index];
    putPixel(dest, x, .rgb8, p[0], p[1], p[2], 255);
}

fn decodeRle(gpa: std.mem.Allocator, bytes: []const u8, h: Header, limits: core.Limits) core.Error!Image {
    _ = try limits.check(h.width, h.height, .rgb8);
    var img = try Image.init(gpa, h.width, h.height, .rgb8, limits);
    errdefer img.deinit(gpa);

    var palette: [256][3]u8 = undefined;
    loadPalette(h, bytes, &palette);

    const end: usize = if (h.image_size != 0) @as(usize, h.pixel_offset) + h.image_size else if (h.file_size != 0) h.file_size else bytes.len;
    var at: usize = h.pixel_offset;
    var x: u32 = 0;
    var y: u32 = 0;

    while (true) {
        if (at + 2 > end) return error.CutShort;
        const count = bytes[at];
        const value = bytes[at + 1];
        at += 2;

        if (count != 0) {
            if (y >= h.height or @as(u64, x) + count > h.width) return error.Corrupt;
            const dest = img.row(h.height - 1 - y);
            var i: u32 = 0;
            while (i < count) : (i += 1) {
                const index = if (h.bpp == 8) value else if (i & 1 == 0) value >> 4 else value & 0x0f;
                rlePixel(&palette, dest, x + i, index);
            }
            x += count;
            continue;
        }

        switch (value) {
            0 => {
                if (y >= h.height) return error.Corrupt;
                x = 0;
                y += 1;
            },
            1 => return img,
            2 => {
                if (at + 2 > end) return error.CutShort;
                const dx = bytes[at];
                const dy = bytes[at + 1];
                at += 2;
                const nx = @as(u64, x) + dx;
                const ny = @as(u64, y) + dy;
                if (nx > h.width or ny > h.height) return error.Corrupt;
                x = @intCast(nx);
                y = @intCast(ny);
            },
            else => {
                const n: u32 = value;
                if (y >= h.height or @as(u64, x) + n > h.width) return error.Corrupt;
                const raw: usize = if (h.bpp == 8) n else (n + 1) / 2;
                const padded = (raw + 1) & ~@as(usize, 1);
                if (at + padded > end) return error.CutShort;
                const dest = img.row(h.height - 1 - y);
                var i: u32 = 0;
                while (i < n) : (i += 1) {
                    const byte = if (h.bpp == 8) bytes[at + @as(usize, i)] else bytes[at + (@as(usize, i) >> 1)];
                    const index = if (h.bpp == 8) byte else if (i & 1 == 0) byte >> 4 else byte & 0x0f;
                    rlePixel(&palette, dest, x + i, index);
                }
                at += padded;
                x += n;
            },
        }
    }
}

/// Reads a BMP image. The caller owns the image and calls `deinit`.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, limits: core.Limits) core.Error!Image {
    const h = try parseHeader(bytes);
    if (h.compression == .rle8 or h.compression == .rle4) {
        return decodeRle(gpa, bytes, h, limits);
    }
    return decodeUncompressed(gpa, bytes, h, limits);
}

fn writeU16(bytes: []u8, at: usize, value: u16) void {
    std.mem.writeInt(u16, bytes[at..][0..2], value, .little);
}

fn writeU32(bytes: []u8, at: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[at..][0..4], value, .little);
}

fn putBytes(dest: []u8, at: usize, bpp: u16, r: u8, g: u8, b: u8, a: u8) void {
    switch (bpp) {
        24 => {
            dest[at] = b;
            dest[at + 1] = g;
            dest[at + 2] = r;
        },
        else => {
            dest[at] = b;
            dest[at + 1] = g;
            dest[at + 2] = r;
            dest[at + 3] = a;
        },
    }
}

/// Writes a BMP image. RGB 8 uses 24 bits, RGBA 8 uses 32 bits with
/// masks, and gray 8 uses a palette. The caller owns the returned bytes.
pub fn encode(gpa: std.mem.Allocator, image: Image) core.Error![]u8 {
    const bpp: u16 = switch (image.format) {
        .rgb8 => 24,
        .rgba8 => 32,
        .gray8 => 8,
        .gray_alpha8 => return error.NotSupported,
    };
    if (image.width == 0 or image.height == 0) return error.Corrupt;
    if (image.width > std.math.maxInt(i32) or image.height > std.math.maxInt(i32)) return error.OverLimit;

    const stride = ((@as(u64, image.width) * bpp + 31) / 32) * 4;
    const image_size = std.math.mul(u64, stride, image.height) catch return error.OverLimit;
    const header_size: usize = if (image.format == .rgba8) 108 else 40;
    const palette_size: usize = if (image.format == .gray8) 256 * 4 else 0;
    const pixel_offset = file_header_len + header_size + palette_size;
    const file_size = std.math.add(u64, pixel_offset, image_size) catch return error.OverLimit;
    if (file_size > std.math.maxInt(u32)) return error.OverLimit;
    const len = std.math.cast(usize, file_size) orelse return error.OverLimit;

    const out = gpa.alloc(u8, len) catch return error.OutOfMemory;
    errdefer gpa.free(out);
    @memset(out, 0);

    out[0] = 'B';
    out[1] = 'M';
    writeU32(out, 2, @intCast(file_size));
    writeU32(out, 10, @intCast(pixel_offset));
    writeU32(out, 14, @intCast(header_size));
    writeU32(out, 18, @intCast(image.width));
    writeU32(out, 22, @intCast(image.height));
    writeU16(out, 26, 1);
    writeU16(out, 28, bpp);
    writeU32(out, 30, if (image.format == .rgba8) @backingInt(Compression.bitfields) else 0);
    writeU32(out, 34, @intCast(image_size));
    writeU32(out, 46, if (image.format == .gray8) 256 else 0);

    if (image.format == .rgba8) {
        writeU32(out, 54, 0x00ff0000);
        writeU32(out, 58, 0x0000ff00);
        writeU32(out, 62, 0x000000ff);
        writeU32(out, 66, 0xff000000);
    }
    if (image.format == .gray8) {
        var i: usize = 0;
        while (i < 256) : (i += 1) {
            const at = file_header_len + 40 + i * 4;
            out[at] = @intCast(i);
            out[at + 1] = @intCast(i);
            out[at + 2] = @intCast(i);
        }
    }

    var y: u32 = 0;
    while (y < image.height) : (y += 1) {
        const source = image.row(y);
        const target_row = image.height - 1 - y;
        const at = pixel_offset + @as(usize, target_row) * @as(usize, @intCast(stride));
        var x: u32 = 0;
        while (x < image.width) : (x += 1) {
            if (image.format == .gray8) {
                out[at + x] = source[x];
            } else {
                const source_at = @as(usize, x) * image.format.bytes();
                putBytes(out, at + @as(usize, x) * (bpp / 8), bpp, source[source_at], source[source_at + 1], source[source_at + 2], if (image.format == .rgba8) source[source_at + 3] else 255);
            }
        }
    }
    return out;
}

fn testInfo(buf: []u8, dib_size: u32, width: i32, height: i32, bpp: u16, compression: u32, colors_used: u32, image_size: u32, pixel_offset: u32) void {
    @memset(buf, 0);
    buf[0] = 'B';
    buf[1] = 'M';
    writeU32(buf, 2, 0);
    writeU32(buf, 10, pixel_offset);
    writeU32(buf, 14, dib_size);
    writeU32(buf, 18, @bitCast(width));
    writeU32(buf, 22, @bitCast(height));
    writeU16(buf, 26, 1);
    writeU16(buf, 28, bpp);
    writeU32(buf, 30, compression);
    writeU32(buf, 34, image_size);
    writeU32(buf, 46, colors_used);
}

fn testCore(buf: []u8, width: u16, height: u16, bpp: u16, pixel_offset: u32) void {
    @memset(buf, 0);
    buf[0] = 'B';
    buf[1] = 'M';
    writeU32(buf, 2, 0);
    writeU32(buf, 10, pixel_offset);
    writeU32(buf, 14, 12);
    writeU16(buf, 18, width);
    writeU16(buf, 20, height);
    writeU16(buf, 22, 1);
    writeU16(buf, 24, bpp);
}

test "bmp: detect the magic" {
    try std.testing.expect(detect("BM"));
    try std.testing.expect(detect("BMxxxx"));
    try std.testing.expect(!detect(""));
    try std.testing.expect(!detect("B"));
    try std.testing.expect(!detect("PM"));
}

test "bmp: a literal 24 bit image decodes bottom up" {
    const data = [_]u8{
        'B', 'M', 70,  0, 0, 0, 0,   0, 0, 0,   54,  0,   0, 0,
        40,  0,   0,   0, 2, 0, 0,   0, 2, 0,   0,   0,   1, 0,
        24,  0,   0,   0, 0, 0, 16,  0, 0, 0,   0,   0,   0, 0,
        0,   0,   0,   0, 0, 0, 0,   0, 0, 0,   0,   0,   0, 0,
        255, 0,   255, 0, 0, 0, 255, 0, 0, 255, 255, 255, 0, 0,
    };
    var img = try decode(std.testing.allocator, &data, .{});
    defer img.deinit(std.testing.allocator);
    try std.testing.expectEqual(core.PixelFormat.rgb8, img.format);
    try std.testing.expectEqual(@as(u32, 2), img.width);
    try std.testing.expectEqual(@as(u32, 2), img.height);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255, 255, 255 }, img.row(0));
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 0, 255, 0 }, img.row(1));
}

test "bmp: palette rows of 1, 4, and 8 bits" {
    const gpa = std.testing.allocator;
    var data: [256]u8 = undefined;

    // 1 bit, two palette entries, bottom up.
    testInfo(&data, 40, 10, 2, 1, 0, 0, 8, 62);
    @memcpy(data[54..62], &[_]u8{ 0, 0, 0, 0, 255, 255, 255, 0 });
    @memcpy(data[62..70], &[_]u8{ 0xff, 0xc0, 0, 0, 0, 0, 0, 0 });
    var one = try decode(gpa, data[0..70], .{});
    defer one.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0 }, one.row(0)[0..3]);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255 }, one.row(1)[0..3]);

    // 4 bits, the high nibble is the left pixel.
    testInfo(&data, 40, 3, 1, 4, 0, 0, 4, 118);
    for (0..16) |i| {
        data[54 + i * 4] = @intCast(i);
        data[55 + i * 4] = @intCast(i * 2);
        data[56 + i * 4] = @intCast(i * 3);
    }
    @memcpy(data[118..122], &[_]u8{ 0x12, 0x30, 0, 0 });
    var four = try decode(gpa, data[0..122], .{});
    defer four.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 6, 4, 2, 9, 6, 3 }, four.row(0));

    // 8 bits, three palette entries.
    testInfo(&data, 40, 3, 1, 8, 0, 3, 4, 66);
    @memcpy(data[54..66], &[_]u8{ 10, 20, 30, 0, 40, 50, 60, 0, 70, 80, 90, 0 });
    @memcpy(data[66..70], &[_]u8{ 2, 1, 0, 0 });
    var eight = try decode(gpa, data[0..70], .{});
    defer eight.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 90, 80, 70, 60, 50, 40, 30, 20, 10 }, eight.row(0));
}

test "bmp: the old core header" {
    const gpa = std.testing.allocator;
    var data: [64]u8 = undefined;
    testCore(&data, 8, 1, 1, 32);
    @memcpy(data[26..32], &[_]u8{ 0, 0, 0, 255, 255, 255 });
    data[32] = 0b10101010;
    var img = try decode(gpa, data[0..36], .{});
    defer img.deinit(gpa);
    try std.testing.expectEqual(core.PixelFormat.rgb8, img.format);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255 }, img.row(0)[0..3]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0 }, img.row(0)[3..6]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0 }, img.row(0)[21..24]);
}

test "bmp: top down rows" {
    const gpa = std.testing.allocator;
    var data: [70]u8 = undefined;
    testInfo(&data, 40, 2, -2, 24, 0, 0, 16, 54);
    @memcpy(data[54..70], &[_]u8{
        255, 0, 0,   255, 0,   0, 0, 0,
        0,   0, 255, 0,   255, 0, 0, 0,
    });
    var img = try decode(gpa, &data, .{});
    defer img.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 0, 0, 255 }, img.row(0));
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 0, 255, 0 }, img.row(1));
}

test "bmp: encode and decode round trip" {
    const gpa = std.testing.allocator;
    var rgb = try Image.init(gpa, 3, 2, .rgb8, .{});
    defer rgb.deinit(gpa);
    for (0..2) |y| {
        for (0..3) |x| {
            const p = rgb.row(@intCast(y));
            p[x * 3] = @intCast(x * 40);
            p[x * 3 + 1] = @intCast(y * 80);
            p[x * 3 + 2] = 7;
        }
    }
    const rgb_bytes = try encode(gpa, rgb);
    defer gpa.free(rgb_bytes);
    try std.testing.expectEqual(@as(u32, 40), readU32(rgb_bytes, 14));
    try std.testing.expectEqual(@as(u16, 24), readU16(rgb_bytes, 28));
    var rgb_back = try decode(gpa, rgb_bytes, .{});
    defer rgb_back.deinit(gpa);
    try std.testing.expectEqual(rgb.format, rgb_back.format);
    try std.testing.expectEqualSlices(u8, rgb.pixels, rgb_back.pixels);

    var rgba = try Image.init(gpa, 3, 2, .rgba8, .{});
    defer rgba.deinit(gpa);
    for (0..2) |y| {
        for (0..3) |x| {
            const p = rgba.row(@intCast(y));
            p[x * 4] = @intCast(x * 40);
            p[x * 4 + 1] = @intCast(y * 80);
            p[x * 4 + 2] = 7;
            p[x * 4 + 3] = @intCast(255 - x * 30 - y);
        }
    }
    const rgba_bytes = try encode(gpa, rgba);
    defer gpa.free(rgba_bytes);
    try std.testing.expectEqual(@as(u32, 108), readU32(rgba_bytes, 14));
    try std.testing.expectEqual(@as(u16, 32), readU16(rgba_bytes, 28));
    try std.testing.expectEqual(@as(u32, 3), readU32(rgba_bytes, 30));
    var rgba_back = try decode(gpa, rgba_bytes, .{});
    defer rgba_back.deinit(gpa);
    try std.testing.expectEqual(rgba.format, rgba_back.format);
    try std.testing.expectEqualSlices(u8, rgba.pixels, rgba_back.pixels);

    var gray = try Image.init(gpa, 5, 3, .gray8, .{});
    defer gray.deinit(gpa);
    for (0..3) |y| {
        for (0..5) |x| gray.row(@intCast(y))[x] = @intCast(x * 20 + y);
    }
    const gray_bytes = try encode(gpa, gray);
    defer gpa.free(gray_bytes);
    try std.testing.expectEqual(@as(u32, 40), readU32(gray_bytes, 14));
    try std.testing.expectEqual(@as(u16, 8), readU16(gray_bytes, 28));
    try std.testing.expectEqual(@as(u32, 256), readU32(gray_bytes, 46));
    var gray_back = try decode(gpa, gray_bytes, .{});
    defer gray_back.deinit(gpa);
    try std.testing.expectEqual(core.PixelFormat.rgb8, gray_back.format);
    for (0..3) |y| {
        for (0..5) |x| {
            const p = gray_back.row(@intCast(y))[x * 3 ..];
            const v = gray.row(@intCast(y))[x];
            try std.testing.expectEqualSlices(u8, &.{ v, v, v }, p[0..3]);
        }
    }
}

test "bmp: 16 bits with default and bit field masks" {
    const gpa = std.testing.allocator;
    var data: [80]u8 = undefined;

    // BI_RGB is 5-5-5.
    testInfo(&data, 40, 2, 1, 16, 0, 0, 4, 54);
    writeU16(data[54..56], 0, 0x7c00);
    writeU16(data[56..58], 0, 0x03e0);
    var plain = try decode(gpa, data[0..58], .{});
    defer plain.deinit(gpa);
    try std.testing.expectEqual(core.PixelFormat.rgb8, plain.format);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 0, 255, 0 }, plain.row(0));

    // BI_BITFIELDS gives 5-6-5 in the masks after the 40 byte header.
    testInfo(&data, 40, 2, 1, 16, 3, 0, 4, 66);
    writeU32(data[54..58], 0, 0xf800);
    writeU32(data[58..62], 0, 0x07e0);
    writeU32(data[62..66], 0, 0x001f);
    writeU16(data[66..68], 0, 0xf800);
    writeU16(data[68..70], 0, 0x001f);
    var fields = try decode(gpa, data[0..70], .{});
    defer fields.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 0, 0, 255 }, fields.row(0));
}

test "bmp: 32 bits with and without an alpha mask" {
    const gpa = std.testing.allocator;
    var data: [160]u8 = undefined;

    // BI_RGB has no mask and gives RGB.
    testInfo(&data, 40, 2, 1, 32, 0, 0, 8, 54);
    @memcpy(data[54..62], &[_]u8{ 1, 2, 3, 255, 4, 5, 6, 255 });
    var plain = try decode(gpa, data[0..62], .{});
    defer plain.deinit(gpa);
    try std.testing.expectEqual(core.PixelFormat.rgb8, plain.format);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 6, 5, 4 }, plain.row(0));

    // A 56 byte header has an alpha mask.
    testInfo(&data, 56, 2, 1, 32, 3, 0, 8, 70);
    writeU32(data[54..58], 0, 0x00ff0000);
    writeU32(data[58..62], 0, 0x0000ff00);
    writeU32(data[62..66], 0, 0x000000ff);
    writeU32(data[66..70], 0, 0xff000000);
    writeU32(data[70..74], 0, 0x78123456);
    writeU32(data[74..78], 0, 0x00abcdef);
    var alpha = try decode(gpa, data[0..78], .{});
    defer alpha.deinit(gpa);
    try std.testing.expectEqual(core.PixelFormat.rgba8, alpha.format);
    try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x34, 0x56, 0x78 }, alpha.row(0)[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0xab, 0xcd, 0xef, 0 }, alpha.row(0)[4..8]);
}

test "bmp: RLE8 encoded, absolute, and end markers" {
    const gpa = std.testing.allocator;
    var data: [160]u8 = undefined;
    testInfo(&data, 40, 4, 2, 8, 1, 4, 16, 70);
    @memcpy(data[54..70], &[_]u8{
        0,  0,  0,  0,
        10, 20, 30, 0,
        40, 50, 60, 0,
        70, 80, 90, 0,
    });
    @memcpy(data[70..86], &[_]u8{
        4, 1, // Four pixels of index 1 on the bottom row.
        0, 0, // End of line.
        0, 3, 0, 1, 2, 0, // Three absolute indices and the pad byte.
        1, 3, // One pixel of index 3.
        0, 0, // End of line.
        0, 1, // End of the bitmap.
    });
    var img = try decode(gpa, data[0..86], .{});
    defer img.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 30, 20, 10, 60, 50, 40, 90, 80, 70 }, img.row(0));
    try std.testing.expectEqualSlices(u8, &.{ 30, 20, 10, 30, 20, 10, 30, 20, 10, 30, 20, 10 }, img.row(1));
}

test "bmp: RLE4 encoded and absolute" {
    const gpa = std.testing.allocator;
    var data: [160]u8 = undefined;
    testInfo(&data, 40, 5, 1, 4, 2, 0, 10, 118);
    for (0..16) |i| {
        data[54 + i * 4] = @intCast(i);
        data[55 + i * 4] = @intCast(i * 5);
        data[56 + i * 4] = @intCast(i * 10);
    }
    @memcpy(data[118..128], &[_]u8{
        0, 3, 0x12, 0x30, // Three absolute pixels: 1, 2, 3.
        2, 0x45, // Two encoded pixels: 4, 5.
        0, 0, // End of line.
        0, 1, // End of the bitmap.
    });
    var img = try decode(gpa, data[0..128], .{});
    defer img.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{
        10, 5, 1, 20, 10, 2, 30, 15, 3, 40, 20, 4, 50, 25, 5,
    }, img.row(0));
}

test "bmp: RLE cannot write outside the image" {
    const gpa = std.testing.allocator;
    var data: [160]u8 = undefined;
    testInfo(&data, 40, 4, 1, 8, 1, 1, 8, 70);
    @memcpy(data[70..78], &[_]u8{ 5, 1, 0, 0, 0, 0, 0, 1 });
    try std.testing.expectError(error.Corrupt, decode(gpa, data[0..78], .{}));

    // A delta that moves below the last row is corrupt.
    testInfo(&data, 40, 4, 1, 8, 1, 1, 8, 70);
    @memcpy(data[70..78], &[_]u8{ 0, 2, 1, 1, 0, 0, 0, 1 });
    try std.testing.expectError(error.Corrupt, decode(gpa, data[0..78], .{}));

    // A second end of line after the only row is corrupt.
    testInfo(&data, 40, 4, 1, 8, 1, 1, 8, 70);
    @memcpy(data[70..78], &[_]u8{ 1, 0, 0, 0, 0, 0, 0, 1 });
    try std.testing.expectError(error.Corrupt, decode(gpa, data[0..78], .{}));
}

test "bmp: the info header sizes with masks" {
    const gpa = std.testing.allocator;
    var data: [256]u8 = undefined;
    const sizes = [_]u32{ 52, 56, 108, 124 };
    for (sizes) |dib| {
        const offset = 14 + dib;
        testInfo(&data, dib, 2, 1, 32, 3, 0, 8, offset);
        writeU32(data[54..58], 0, 0x00ff0000);
        writeU32(data[58..62], 0, 0x0000ff00);
        writeU32(data[62..66], 0, 0x000000ff);
        if (dib >= 56) writeU32(data[66..70], 0, 0xff000000);
        writeU32(data[offset..][0..4], 0, 0x78123456);
        writeU32(data[offset + 4 ..][0..4], 0, 0x00abcdef);
        var img = try decode(gpa, data[0 .. offset + 8], .{});
        defer img.deinit(gpa);
        if (dib == 52) {
            try std.testing.expectEqual(core.PixelFormat.rgb8, img.format);
            try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x34, 0x56, 0xab, 0xcd, 0xef }, img.row(0));
        } else {
            try std.testing.expectEqual(core.PixelFormat.rgba8, img.format);
            try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x34, 0x56, 0x78, 0xab, 0xcd, 0xef, 0 }, img.row(0));
        }
    }

    // A 40 byte header with bit fields has three masks and no alpha.
    testInfo(&data, 40, 2, 1, 32, 3, 0, 8, 66);
    writeU32(data[54..58], 0, 0x00ff0000);
    writeU32(data[58..62], 0, 0x0000ff00);
    writeU32(data[62..66], 0, 0x000000ff);
    writeU32(data[66..70], 0, 0x78123456);
    writeU32(data[70..74], 0, 0x00abcdef);
    var img = try decode(gpa, data[0..74], .{});
    defer img.deinit(gpa);
    try std.testing.expectEqual(core.PixelFormat.rgb8, img.format);
    try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x34, 0x56, 0xab, 0xcd, 0xef }, img.row(0));
}

test "bmp: RLE delta moves the cursor" {
    const gpa = std.testing.allocator;
    var data: [96]u8 = undefined;
    testInfo(&data, 40, 6, 2, 8, 1, 3, 14, 66);
    @memcpy(data[54..66], &[_]u8{
        0,  0,  0,  0,
        10, 20, 30, 0,
        40, 50, 60, 0,
    });
    @memcpy(data[66..80], &[_]u8{
        2, 1, // Two pixels of index 1.
        0, 2, 2, 0, // Delta two pixels to the right.
        2, 2, // Two pixels of index 2.
        0, 0, // End of line.
        6, 0, // Six pixels of index 0.
        0, 1, // End of the bitmap.
    });
    var img = try decode(gpa, data[0..80], .{});
    defer img.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{
        30, 20, 10, 30, 20, 10, 0, 0, 0, 0, 0, 0, 60, 50, 40, 60, 50, 40,
    }, img.row(1));
}

test "bmp: 32 bit BI_RGB uses the alpha mask of a V4 header" {
    const gpa = std.testing.allocator;
    var data: [140]u8 = undefined;
    testInfo(&data, 108, 2, 1, 32, 0, 0, 8, 122);
    writeU32(data[66..70], 0, 0xff000000);
    @memcpy(data[122..130], &[_]u8{ 1, 2, 3, 0x7f, 4, 5, 6, 0 });
    var img = try decode(gpa, data[0..130], .{});
    defer img.deinit(gpa);
    try std.testing.expectEqual(core.PixelFormat.rgba8, img.format);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 0x7f, 6, 5, 4, 0 }, img.row(0));
}

test "bmp: an image over the limits" {
    var data: [70]u8 = undefined;
    testInfo(&data, 40, 2, 2, 24, 0, 0, 16, 54);
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.OverLimit, decode(gpa, &data, .{ .max_pixels = 3 }));
    try std.testing.expectError(error.OverLimit, decode(gpa, &data, .{ .max_width = 1 }));
    try std.testing.expectError(error.OverLimit, decode(gpa, &data, .{ .max_bytes = 11 }));
}

test "bmp: a header cut at each byte" {
    var data: [70]u8 = undefined;
    testInfo(&data, 40, 2, 2, 24, 0, 0, 16, 54);
    const gpa = std.testing.allocator;
    var cut: usize = 0;
    while (cut < data.len) : (cut += 1) {
        const result = decode(gpa, data[0..cut], .{});
        if (cut < 2) {
            try std.testing.expectError(error.NotThisFormat, result);
        } else {
            try std.testing.expectError(error.CutShort, result);
        }
    }
}

test "bmp: corrupt fields" {
    var data: [256]u8 = undefined;
    const gpa = std.testing.allocator;

    testInfo(&data, 40, 2, 2, 24, 0, 0, 16, 54);
    data[0] = 'P';
    try std.testing.expectError(error.NotThisFormat, decode(gpa, data[0..70], .{}));

    testInfo(&data, 64, 2, 2, 24, 0, 0, 16, 54);
    try std.testing.expectError(error.NotSupported, decode(gpa, data[0..70], .{}));

    testInfo(&data, 40, 2, 2, 24, 4, 0, 16, 54);
    try std.testing.expectError(error.NotSupported, decode(gpa, data[0..70], .{}));

    testInfo(&data, 40, 2, 2, 24, 0, 0, 16, 54);
    writeU16(data[26..28], 0, 2);
    try std.testing.expectError(error.Corrupt, decode(gpa, data[0..70], .{}));

    testInfo(&data, 40, 0, 2, 24, 0, 0, 16, 54);
    try std.testing.expectError(error.Corrupt, decode(gpa, data[0..70], .{}));

    testInfo(&data, 40, 2, 0, 24, 0, 0, 16, 54);
    try std.testing.expectError(error.Corrupt, decode(gpa, data[0..70], .{}));

    testInfo(&data, 40, 2, 2, 2, 0, 0, 16, 54);
    try std.testing.expectError(error.Corrupt, decode(gpa, data[0..70], .{}));

    testInfo(&data, 40, 2, 2, 8, 2, 0, 16, 54);
    try std.testing.expectError(error.Corrupt, decode(gpa, data[0..70], .{}));

    testInfo(&data, 40, 2, 2, 24, 0, 0, 16, 53);
    try std.testing.expectError(error.Corrupt, decode(gpa, data[0..70], .{}));

    testInfo(&data, 40, 2, 2, 24, 0, 0, 16, 1000);
    try std.testing.expectError(error.CutShort, decode(gpa, data[0..70], .{}));

    testInfo(&data, 40, 2, 2, 24, 0, 0, 1000, 54);
    try std.testing.expectError(error.CutShort, decode(gpa, data[0..70], .{}));

    testInfo(&data, 40, 2, 2, 8, 0, 257, 0, 54);
    try std.testing.expectError(error.Corrupt, decode(gpa, data[0..70], .{}));

    testInfo(&data, 40, 2, 2, 8, 0, 2, 0, 58);
    try std.testing.expectError(error.Corrupt, decode(gpa, data[0..70], .{}));

    testInfo(&data, 56, 2, 1, 32, 3, 0, 8, 70);
    writeU32(data[54..58], 0, 0x0f00ff00);
    writeU32(data[58..62], 0, 0x0000ff00);
    writeU32(data[62..66], 0, 0x000000ff);
    try std.testing.expectError(error.Corrupt, decode(gpa, data[0..78], .{}));

    testInfo(&data, 40, 4, -1, 8, 1, 1, 4, 58);
    try std.testing.expectError(error.Corrupt, decode(gpa, data[0..62], .{}));
}

test "bmp: the file size field is checked" {
    var data: [70]u8 = undefined;
    const gpa = std.testing.allocator;
    testInfo(&data, 40, 2, 2, 24, 0, 0, 16, 54);
    writeU32(data[2..6], 0, 100);
    try std.testing.expectError(error.CutShort, decode(gpa, &data, .{}));
    writeU32(data[2..6], 0, 40);
    try std.testing.expectError(error.Corrupt, decode(gpa, &data, .{}));
    writeU32(data[2..6], 0, 60);
    try std.testing.expectError(error.Corrupt, decode(gpa, &data, .{}));
    testInfo(&data, 40, 2, 2, 24, 0, 0, 0, 54);
    writeU32(data[2..6], 0, 60);
    try std.testing.expectError(error.Corrupt, decode(gpa, &data, .{}));
    writeU32(data[2..6], 0, 70);
    var img = try decode(gpa, &data, .{});
    img.deinit(gpa);
}

test "bmp: the V5 color profile size is checked" {
    var data: [256]u8 = undefined;
    const gpa = std.testing.allocator;
    testInfo(&data, 124, 2, 1, 32, 3, 0, 8, 138);
    writeU32(data[54..58], 0, 0x00ff0000);
    writeU32(data[58..62], 0, 0x0000ff00);
    writeU32(data[62..66], 0, 0x000000ff);
    writeU32(data[66..70], 0, 0xff000000);
    writeU32(data[126..130], 0, 124);
    writeU32(data[130..134], 0, 1000);
    try std.testing.expectError(error.CutShort, decode(gpa, data[0..146], .{}));
    writeU32(data[126..130], 0, 0);
    writeU32(data[130..134], 0, 1);
    try std.testing.expectError(error.Corrupt, decode(gpa, data[0..146], .{}));
}

test "bmp: the rows are checked against the data before the allocation" {
    var data: [62]u8 = undefined;
    testInfo(&data, 40, 1000, 1000, 24, 0, 0, 0, 54);
    try std.testing.expectError(error.CutShort, decode(std.testing.failing_allocator, &data, .{}));
}

test "bmp: an RLE stream cut at each byte" {
    const gpa = std.testing.allocator;
    var data: [86]u8 = undefined;
    testInfo(&data, 40, 4, 2, 8, 1, 4, 0, 70);
    @memcpy(data[54..70], &[_]u8{ 0, 0, 0, 0, 10, 20, 30, 0, 40, 50, 60, 0, 70, 80, 90, 0 });
    @memcpy(data[70..86], &[_]u8{ 4, 1, 0, 0, 0, 3, 0, 1, 2, 0, 1, 3, 0, 0, 0, 1 });
    var img = try decode(gpa, &data, .{});
    img.deinit(gpa);
    for (0..data.len) |cut| {
        if (decode(gpa, data[0..cut], .{})) |image| {
            var short = image;
            short.deinit(gpa);
            return error.TestUnexpectedResult;
        } else |err| {
            if (cut >= 2) try std.testing.expectEqual(error.CutShort, err);
        }
    }
}

test "bmp: mutated files give an image or an error" {
    const gpa = std.testing.allocator;
    var rle8: [86]u8 = undefined;
    testInfo(&rle8, 40, 4, 2, 8, 1, 4, 0, 70);
    @memcpy(rle8[54..70], &[_]u8{ 0, 0, 0, 0, 10, 20, 30, 0, 40, 50, 60, 0, 70, 80, 90, 0 });
    @memcpy(rle8[70..86], &[_]u8{ 4, 1, 0, 0, 0, 3, 0, 1, 2, 0, 1, 3, 0, 2, 1, 0 });
    var rle4: [72]u8 = undefined;
    testInfo(&rle4, 40, 5, 1, 4, 2, 2, 0, 62);
    @memcpy(rle4[54..62], &[_]u8{ 1, 2, 3, 0, 4, 5, 6, 0 });
    @memcpy(rle4[62..72], &[_]u8{ 0, 3, 0x10, 0x10, 2, 0x01, 0, 0, 0, 1 });
    var fields: [78]u8 = undefined;
    testInfo(&fields, 56, 2, -1, 32, 3, 0, 8, 70);
    writeU32(&fields, 54, 0x00ff0000);
    writeU32(&fields, 58, 0x0000ff00);
    writeU32(&fields, 62, 0x000000ff);
    writeU32(&fields, 66, 0xff000000);
    writeU32(&fields, 70, 0x78123456);
    writeU32(&fields, 74, 0x00abcdef);
    var core_header: [36]u8 = undefined;
    testCore(&core_header, 8, 1, 1, 32);
    @memcpy(core_header[26..32], &[_]u8{ 0, 0, 0, 255, 255, 255 });
    core_header[32] = 0xaa;
    var bits16: [58]u8 = undefined;
    testInfo(&bits16, 40, 2, 1, 16, 0, 0, 4, 54);
    writeU16(&bits16, 54, 0x7c00);
    writeU16(&bits16, 56, 0x03e0);
    const seeds = [_][]const u8{ &rle8, &rle4, &fields, &core_header, &bits16 };

    var prng = std.Random.DefaultPrng.init(0xb3b);
    const random = prng.random();
    var buf: [128]u8 = undefined;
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
        }
    }
}
