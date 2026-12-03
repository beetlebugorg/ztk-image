//! The reader and the writer of the PNM family: PBM, PGM, and PPM, in the
//! plain and the raw form. The header parser reads decimal fields and
//! skips comments. A raw raster starts after one whitespace byte. PBM
//! bits give black and white. PGM and PPM samples scale to 8 bits.
// SPDX-License-Identifier: MIT

const std = @import("std");
const core = @import("../core/core.zig");
const Image = @import("../core/image.zig").Image;

/// The options of `encode`. `ascii` selects the plain form.
pub const Options = struct {
    ascii: bool = false,
};

/// True when the bytes start with the magic number P1 to P6.
pub fn detect(bytes: []const u8) bool {
    return bytes.len >= 2 and bytes[0] == 'P' and bytes[1] >= '1' and bytes[1] <= '6';
}

fn isSpace(b: u8) bool {
    return switch (b) {
        ' ', '\t', '\n', '\r', 0x0b, 0x0c => true,
        else => false,
    };
}

const Parser = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn skipSpace(self: *Parser) bool {
        while (true) {
            while (self.pos < self.bytes.len and isSpace(self.bytes[self.pos])) self.pos += 1;
            if (self.pos >= self.bytes.len or self.bytes[self.pos] != '#') break;
            while (self.pos < self.bytes.len and self.bytes[self.pos] != '\n') self.pos += 1;
        }
        return self.pos < self.bytes.len;
    }

    fn token(self: *Parser) ?[]const u8 {
        if (!self.skipSpace()) return null;
        const start = self.pos;
        while (self.pos < self.bytes.len and !isSpace(self.bytes[self.pos]) and self.bytes[self.pos] != '#') self.pos += 1;
        return self.bytes[start..self.pos];
    }

    fn next(self: *Parser) core.Error![]const u8 {
        return self.token() orelse error.CutShort;
    }

    fn bit(self: *Parser) core.Error!u8 {
        if (!self.skipSpace()) return error.CutShort;
        const value = self.bytes[self.pos];
        self.pos += 1;
        if (value != '0' and value != '1') return error.Corrupt;
        return value;
    }
};

fn number(text: []const u8) core.Error!u32 {
    if (text.len == 0) return error.Corrupt;
    var value: u32 = 0;
    for (text) |b| {
        if (b < '0' or b > '9') return error.Corrupt;
        value = std.math.mul(u32, value, 10) catch return error.Corrupt;
        value = std.math.add(u32, value, b - '0') catch return error.Corrupt;
    }
    return value;
}

fn scale(value: u32, maxval: u32) u8 {
    if (maxval == 255) return @intCast(value);
    return @intCast((value * 255 + maxval / 2) / maxval);
}

fn sampleValue(text: []const u8, maxval: u32) core.Error!u8 {
    const value = try number(text);
    if (value > maxval) return error.Corrupt;
    return scale(value, maxval);
}

/// Reads the first image of `bytes`. The raw forms read no byte after
/// the first raster.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, limits: core.Limits) core.Error!Image {
    if (bytes.len < 2) return error.CutShort;
    if (!detect(bytes)) return error.NotThisFormat;
    const kind = bytes[1] - '0';
    var parser = Parser{ .bytes = bytes, .pos = 2 };
    const width = try number(try parser.next());
    const height = try number(try parser.next());
    const has_maxval = kind != 1 and kind != 4;
    const maxval: u32 = if (has_maxval) try number(try parser.next()) else 1;
    if (has_maxval and maxval == 0) return error.Corrupt;
    const format: core.PixelFormat = switch (kind) {
        1, 2, 4, 5 => .gray8,
        else => .rgb8,
    };
    const pixel_bytes = try limits.check(width, height, format);
    if (maxval > 255) return error.NotSupported;
    if (kind >= 4) {
        return decodeRaw(gpa, bytes, parser.pos, kind, width, height, maxval, format, pixel_bytes, limits);
    }
    return decodePlain(gpa, &parser, kind, width, height, maxval, limits);
}

fn decodePlain(
    gpa: std.mem.Allocator,
    parser: *Parser,
    kind: u8,
    width: u32,
    height: u32,
    maxval: u32,
    limits: core.Limits,
) core.Error!Image {
    const format: core.PixelFormat = if (kind == 3) .rgb8 else .gray8;
    var image = try Image.init(gpa, width, height, format, limits);
    errdefer image.deinit(gpa);
    for (0..@as(usize, height)) |y| {
        const out = image.row(@intCast(y));
        if (kind == 1) {
            for (0..@as(usize, width)) |x| {
                const value = try parser.bit();
                out[x] = if (value == '0') 255 else 0;
            }
        } else if (kind == 2) {
            for (0..@as(usize, width)) |x| {
                out[x] = try sampleValue(try parser.next(), maxval);
            }
        } else {
            for (0..@as(usize, width)) |x| {
                out[x * 3] = try sampleValue(try parser.next(), maxval);
                out[x * 3 + 1] = try sampleValue(try parser.next(), maxval);
                out[x * 3 + 2] = try sampleValue(try parser.next(), maxval);
            }
        }
    }
    return image;
}

fn decimalLen(value: u8) usize {
    return if (value >= 100) 3 else if (value >= 10) 2 else 1;
}

fn writeDecimal(out: []u8, start: usize, value: u8) usize {
    var pos = start;
    if (value >= 100) {
        out[pos] = '0' + value / 100;
        out[pos + 1] = '0' + (value / 10) % 10;
        out[pos + 2] = '0' + value % 10;
        pos += 3;
    } else if (value >= 10) {
        out[pos] = '0' + value / 10;
        out[pos + 1] = '0' + value % 10;
        pos += 2;
    } else {
        out[pos] = '0' + value;
        pos += 1;
    }
    return pos;
}

/// Writes `image` as PGM or PPM. `gray8` gives P2 or P5, and `rgb8`
/// gives P3 or P6. Any other pixel format gives `error.NotSupported`.
pub fn encode(gpa: std.mem.Allocator, image: Image, options: Options) core.Error![]u8 {
    if (image.format != .gray8 and image.format != .rgb8) return error.NotSupported;
    if (image.width == 0 or image.height == 0) return error.Corrupt;
    const channels = image.format.bytes();
    const row_bytes = std.math.mul(usize, image.width, channels) catch return error.Corrupt;
    const stride_bytes = std.math.mul(usize, image.stride, image.height) catch return error.Corrupt;
    if (image.stride < row_bytes or image.pixels.len < stride_bytes) return error.Corrupt;
    const raster_bytes = std.math.mul(usize, row_bytes, image.height) catch return error.OverLimit;
    const magic: u8 = if (options.ascii)
        (if (image.format == .gray8) '2' else '3')
    else
        (if (image.format == .gray8) '5' else '6');
    var header_buffer: [64]u8 = undefined;
    const header = std.fmt.bufPrint(&header_buffer, "P{c}\n{d} {d}\n255\n", .{ magic, image.width, image.height }) catch return error.Corrupt;
    if (!options.ascii) {
        const total = std.math.add(usize, header.len, raster_bytes) catch return error.OverLimit;
        const out = gpa.alloc(u8, total) catch return error.OutOfMemory;
        @memcpy(out[0..header.len], header);
        var pos = header.len;
        for (0..@as(usize, image.height)) |y| {
            const source = image.row(@intCast(y));
            @memcpy(out[pos..][0..row_bytes], source[0..row_bytes]);
            pos += row_bytes;
        }
        return out;
    }
    var digit_sum: usize = 0;
    for (0..@as(usize, image.height)) |y| {
        const source = image.row(@intCast(y));
        for (source[0..row_bytes]) |value| {
            digit_sum = std.math.add(usize, digit_sum, decimalLen(value)) catch return error.OverLimit;
        }
    }
    const with_digits = std.math.add(usize, header.len, digit_sum) catch return error.OverLimit;
    const total = std.math.add(usize, with_digits, raster_bytes) catch return error.OverLimit;
    const out = gpa.alloc(u8, total) catch return error.OutOfMemory;
    @memcpy(out[0..header.len], header);
    var pos = header.len;
    for (0..@as(usize, image.height)) |y| {
        const source = image.row(@intCast(y));
        for (source[0..row_bytes], 0..) |value, i| {
            if (i != 0) {
                out[pos] = ' ';
                pos += 1;
            }
            pos = writeDecimal(out, pos, value);
        }
        out[pos] = '\n';
        pos += 1;
    }
    return out;
}

fn decodeRaw(
    gpa: std.mem.Allocator,
    bytes: []const u8,
    pos: usize,
    kind: u8,
    width: u32,
    height: u32,
    maxval: u32,
    format: core.PixelFormat,
    pixel_bytes: usize,
    limits: core.Limits,
) core.Error!Image {
    var start = pos;
    if (start < bytes.len and bytes[start] == '#') {
        while (start < bytes.len and bytes[start] != '\n' and bytes[start] != '\r') start += 1;
        if (start >= bytes.len) return error.CutShort;
    }
    if (start >= bytes.len) return error.CutShort;
    const separator = bytes[start];
    start += 1;
    if (separator == '\r' and start < bytes.len and bytes[start] == '\n') start += 1;
    if (kind == 4) {
        const row_bytes_wide = (@as(u64, width) + 7) / 8;
        const total = row_bytes_wide * @as(u64, height);
        if (total > bytes.len - start) return error.CutShort;
        const row_bytes: usize = @intCast(row_bytes_wide);
        var image = try Image.init(gpa, width, height, format, limits);
        errdefer image.deinit(gpa);
        for (0..@as(usize, height)) |y| {
            const source = bytes[start + y * row_bytes ..][0..row_bytes];
            const out = image.row(@intCast(y));
            for (0..@as(usize, width)) |x| {
                const shift: u3 = @intCast(7 - (x & 7));
                const bit = (source[x >> 3] >> shift) & 1;
                out[x] = if (bit == 1) 0 else 255;
            }
        }
        return image;
    }
    if (pixel_bytes > bytes.len - start) return error.CutShort;
    var image = try Image.init(gpa, width, height, format, limits);
    errdefer image.deinit(gpa);
    const channels = format.bytes();
    const row_bytes = @as(usize, width) * channels;
    for (0..@as(usize, height)) |y| {
        const source = bytes[start + y * row_bytes ..][0..row_bytes];
        const out = image.row(@intCast(y));
        if (maxval == 255) {
            @memcpy(out, source);
        } else {
            for (source, 0..) |value, i| {
                if (value > maxval) return error.Corrupt;
                out[i] = scale(value, maxval);
            }
        }
    }
    return image;
}

test "pnm: detect the six magic numbers" {
    const magics = [_][]const u8{ "P1", "P2", "P3", "P4", "P5", "P6" };
    for (magics) |magic| {
        try std.testing.expect(detect(magic));
    }
    try std.testing.expect(!detect(""));
    try std.testing.expect(!detect("P"));
    try std.testing.expect(!detect("P0"));
    try std.testing.expect(!detect("P7"));
    try std.testing.expect(!detect("p6"));
    try std.testing.expect(!detect(" P6"));
}

test "pnm: P1 and P4 give black and white" {
    const gpa = std.testing.allocator;
    const plain = "P1\n# a comment\n4 2\n0 1 1 0\n1 0 0 1\n";
    var a = try decode(gpa, plain, .{});
    defer a.deinit(gpa);
    try std.testing.expectEqual(core.PixelFormat.gray8, a.format);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 0, 0, 255, 0, 255, 255, 0 }, a.pixels);

    const compact = "P1\n4 1\n0110\n";
    var c = try decode(gpa, compact, .{});
    defer c.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 0, 0, 255 }, c.pixels);

    const raw = "P4\n10 2\n" ++ [_]u8{ 0xff, 0xc0, 0x00, 0x00 };
    var b = try decode(gpa, raw, .{});
    defer b.deinit(gpa);
    const expected = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 };
    try std.testing.expectEqualSlices(u8, &expected, b.pixels);
}

test "pnm: P2 and P5 scale a small maximum value" {
    const gpa = std.testing.allocator;
    const plain = "P2\n# before width\n4\n# before height\n1\n15\n0 5 10 15\n";
    var a = try decode(gpa, plain, .{});
    defer a.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 85, 170, 255 }, a.pixels);

    const raw = "P5\n4 1\n15\n" ++ [_]u8{ 0, 5, 10, 15 };
    var b = try decode(gpa, raw, .{});
    defer b.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 85, 170, 255 }, b.pixels);
}

test "pnm: P3 and P6 give rgb8" {
    const gpa = std.testing.allocator;
    const plain = "P3\n2 1\n255\n255 0 0 0 255 128\n";
    var a = try decode(gpa, plain, .{});
    defer a.deinit(gpa);
    try std.testing.expectEqual(core.PixelFormat.rgb8, a.format);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 0, 0, 0, 255, 128 }, a.pixels);

    const raw = "P6\n2 1\n255\n" ++ [_]u8{ 255, 0, 0, 0, 255, 128 };
    var b = try decode(gpa, raw, .{});
    defer b.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 0, 0, 0, 255, 128 }, b.pixels);
}

test "pnm: a comment may follow the last header field" {
    const gpa = std.testing.allocator;
    const raw = "P5\n1 1\n255# one pixel\n#";
    var a = try decode(gpa, raw, .{});
    defer a.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &[_]u8{'#'}, a.pixels);

    const raw_pgm = "P5\n1 1\n15# gray\n" ++ [_]u8{15};
    var b = try decode(gpa, raw_pgm, .{});
    defer b.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &[_]u8{255}, b.pixels);

    const plain = "P2\n1 1\n15# gray\n15";
    var c = try decode(gpa, plain, .{});
    defer c.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &[_]u8{255}, c.pixels);

    const bitmap = "P4\n8 1# bits\n" ++ [_]u8{0x80};
    var d = try decode(gpa, bitmap, .{});
    defer d.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 255, 255, 255, 255, 255, 255, 255 }, d.pixels);
}

test "pnm: a raw decode stops after the first image" {
    const gpa = std.testing.allocator;
    const bytes = "P5\n2 1\n255\n" ++ [_]u8{ 1, 2 } ++ "P5\n1 1\n255\n" ++ [_]u8{9};
    var image = try decode(gpa, bytes, .{});
    defer image.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 1, 2 }, image.pixels);

    const hash = "P5\n1 1\n255\n#";
    var second = try decode(gpa, hash, .{});
    defer second.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &[_]u8{'#'}, second.pixels);

    const spaced = "P5\n1 1\n255 #c\n" ++ [_]u8{7};
    var third = try decode(gpa, spaced, .{});
    defer third.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &[_]u8{'#'}, third.pixels);
}

test "pnm: a maximum value over 255 is not supported" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.NotSupported, decode(gpa, "P5\n1 1\n256\n" ++ [_]u8{ 0, 1 }, .{}));
    try std.testing.expectError(error.NotSupported, decode(gpa, "P2\n1 1\n65535\n0", .{}));
}

test "pnm: the limits apply before the raster is read" {
    const gpa = std.testing.allocator;
    const limits: core.Limits = .{ .max_pixels = 99 };
    try std.testing.expectError(error.OverLimit, decode(gpa, "P5\n10 10\n255\n", limits));
    const narrow: core.Limits = .{ .max_width = 9 };
    try std.testing.expectError(error.OverLimit, decode(gpa, "P6\n10 1\n255\n", narrow));
}

test "pnm: corrupt fields give an error" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.NotThisFormat, decode(gpa, "P7\n1 1\n255\n", .{}));
    try std.testing.expectError(error.Corrupt, decode(gpa, "P5\nx 1\n255\n", .{}));
    try std.testing.expectError(error.Corrupt, decode(gpa, "P5\n0 1\n255\n", .{}));
    try std.testing.expectError(error.Corrupt, decode(gpa, "P5\n1 1\n0\n", .{}));
    try std.testing.expectError(error.Corrupt, decode(gpa, "P5\n1 1\n-1\n", .{}));
    try std.testing.expectError(error.Corrupt, decode(gpa, "P2\n1 1\n15\n16\n", .{}));
    try std.testing.expectError(error.Corrupt, decode(gpa, "P1\n1 1\n2\n", .{}));
    try std.testing.expectError(error.Corrupt, decode(gpa, "P5\n1 1\n15\n" ++ [_]u8{16}, .{}));
}

test "pnm: each cut of a raw header gives CutShort" {
    const gpa = std.testing.allocator;
    const headers = [_][]const u8{
        "P1\n2 1\n",
        "P2\n2 1\n255\n",
        "P3\n2 1\n255\n",
        "P4\n2 1\n",
        "P5\n2 1\n255\n",
        "P6\n2 1\n255\n",
    };
    for (headers) |header| {
        for (0..header.len + 1) |cut| {
            try std.testing.expectError(error.CutShort, decode(gpa, header[0..cut], .{}));
        }
    }
    const header = "P6\n2 1\n255\n";
    const full = header ++ [_]u8{ 1, 2, 3, 4, 5, 6 };
    try std.testing.expectError(error.CutShort, decode(gpa, full[0 .. header.len + 2], .{}));
    const p4_short = "P4\n9 1\n" ++ [_]u8{0xff};
    try std.testing.expectError(error.CutShort, decode(gpa, p4_short, .{}));
}

test "pnm: gray8 round trip in the raw and the plain form" {
    const gpa = std.testing.allocator;
    var source = try Image.init(gpa, 5, 3, .gray8, .{});
    defer source.deinit(gpa);
    for (source.pixels, 0..) |*value, i| value.* = @intCast((i * 37) % 256);
    for ([_]bool{ false, true }) |ascii| {
        const encoded = try encode(gpa, source, .{ .ascii = ascii });
        defer gpa.free(encoded);
        const magic = if (ascii) "P2\n" else "P5\n";
        try std.testing.expect(std.mem.startsWith(u8, encoded, magic));
        var decoded = try decode(gpa, encoded, .{});
        defer decoded.deinit(gpa);
        try std.testing.expectEqual(source.width, decoded.width);
        try std.testing.expectEqual(source.height, decoded.height);
        try std.testing.expectEqual(core.PixelFormat.gray8, decoded.format);
        try std.testing.expectEqualSlices(u8, source.pixels, decoded.pixels);
    }
}

test "pnm: rgb8 round trip in the raw and the plain form" {
    const gpa = std.testing.allocator;
    var source = try Image.init(gpa, 4, 2, .rgb8, .{});
    defer source.deinit(gpa);
    for (source.pixels, 0..) |*value, i| value.* = @intCast((i * 53) % 256);
    for ([_]bool{ false, true }) |ascii| {
        const encoded = try encode(gpa, source, .{ .ascii = ascii });
        defer gpa.free(encoded);
        const magic = if (ascii) "P3\n" else "P6\n";
        try std.testing.expect(std.mem.startsWith(u8, encoded, magic));
        var decoded = try decode(gpa, encoded, .{});
        defer decoded.deinit(gpa);
        try std.testing.expectEqual(core.PixelFormat.rgb8, decoded.format);
        try std.testing.expectEqualSlices(u8, source.pixels, decoded.pixels);
    }
}

test "pnm: encode refuses the other pixel formats" {
    const gpa = std.testing.allocator;
    var rgba = try Image.init(gpa, 1, 1, .rgba8, .{});
    defer rgba.deinit(gpa);
    try std.testing.expectError(error.NotSupported, encode(gpa, rgba, .{}));
    var gray_alpha = try Image.init(gpa, 1, 1, .gray_alpha8, .{});
    defer gray_alpha.deinit(gpa);
    try std.testing.expectError(error.NotSupported, encode(gpa, gray_alpha, .{}));
}
