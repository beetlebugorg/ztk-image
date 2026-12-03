//! The EXIF reader. EXIF data has the structure of TIFF: a header, then
//! image file directories (IFDs) of 12-byte entries. The reader finds the
//! IFDs from the header and the pointer tags, checks each offset and size,
//! and gives the entries. It reads only, makes no allocation, and walks at
//! most five IFDs.
// SPDX-License-Identifier: MIT

const std = @import("std");
const core = @import("../core/core.zig");

/// The byte order of the TIFF data.
pub const ByteOrder = enum { little, big };

/// The IFDs that the reader knows.
pub const Ifd = enum { ifd0, ifd1, exif, gps, interop };

/// The TIFF types 1 to 12. Other type numbers give `unknown`.
pub const Type = enum(u16) {
    byte = 1,
    ascii = 2,
    short = 3,
    long = 4,
    rational = 5,
    sbyte = 6,
    undefined = 7,
    sshort = 8,
    slong = 9,
    srational = 10,
    float = 11,
    double = 12,
    _,

    /// The size of one value in bytes, or null for an unknown type.
    pub fn size(self: Type) ?u8 {
        return switch (self) {
            .byte, .ascii, .sbyte, .undefined => 1,
            .short, .sshort => 2,
            .long, .slong, .float => 4,
            .rational, .srational, .double => 8,
            _ => null,
        };
    }
};

/// An unsigned rational value.
pub const Rational = struct { num: u32, den: u32 };

/// A signed rational value.
pub const SRational = struct { num: i32, den: i32 };

fn readU16(bytes: []const u8, order: ByteOrder) u16 {
    return switch (order) {
        .little => std.mem.readInt(u16, bytes[0..2], .little),
        .big => std.mem.readInt(u16, bytes[0..2], .big),
    };
}

fn readU32(bytes: []const u8, order: ByteOrder) u32 {
    return switch (order) {
        .little => std.mem.readInt(u32, bytes[0..4], .little),
        .big => std.mem.readInt(u32, bytes[0..4], .big),
    };
}

fn readI32(bytes: []const u8, order: ByteOrder) i32 {
    return switch (order) {
        .little => std.mem.readInt(i32, bytes[0..4], .little),
        .big => std.mem.readInt(i32, bytes[0..4], .big),
    };
}

/// One entry of an IFD. `value` points inside the input.
pub const Entry = struct {
    tag: u16,
    type: Type,
    count: u32,
    /// The bytes of the values. Empty for an unknown type.
    value: []const u8,
    order: ByteOrder,

    /// Value `i` as an unsigned integer, for BYTE, SHORT, and LONG.
    /// Null for another type or for `i >= count`.
    pub fn uint(self: Entry, i: u32) ?u32 {
        if (i >= self.count) return null;
        const at = @as(usize, i);
        return switch (self.type) {
            .byte => if (at < self.value.len) self.value[at] else null,
            .short => blk: {
                const start = @as(u64, i) * 2;
                if (start + 2 > @as(u64, self.value.len)) break :blk null;
                break :blk readU16(self.value[@intCast(start)..], self.order);
            },
            .long => blk: {
                const start = @as(u64, i) * 4;
                if (start + 4 > @as(u64, self.value.len)) break :blk null;
                break :blk readU32(self.value[@intCast(start)..], self.order);
            },
            else => null,
        };
    }

    /// Value `i` as an unsigned rational, for RATIONAL.
    /// Null for another type or for `i >= count`.
    pub fn rational(self: Entry, i: u32) ?Rational {
        if (i >= self.count or self.type != .rational) return null;
        const start = @as(u64, i) * 8;
        if (start + 8 > @as(u64, self.value.len)) return null;
        return .{
            .num = readU32(self.value[@intCast(start)..], self.order),
            .den = readU32(self.value[@intCast(start + 4)..], self.order),
        };
    }

    /// Value `i` as a signed rational, for SRATIONAL.
    /// Null for another type or for `i >= count`.
    pub fn srational(self: Entry, i: u32) ?SRational {
        if (i >= self.count or self.type != .srational) return null;
        const start = @as(u64, i) * 8;
        if (start + 8 > @as(u64, self.value.len)) return null;
        return .{
            .num = readI32(self.value[@intCast(start)..], self.order),
            .den = readI32(self.value[@intCast(start + 4)..], self.order),
        };
    }

    /// The text of an ASCII value, up to the first 0 byte.
    pub fn ascii(self: Entry) ?[]const u8 {
        if (self.type != .ascii) return null;
        const end = std.mem.indexOfScalar(u8, self.value, 0) orelse self.value.len;
        return self.value[0..end];
    }
};

/// The orientation of the image, from tag 0x0112.
pub const Orientation = enum(u8) {
    top_left = 1,
    top_right = 2,
    bottom_right = 3,
    bottom_left = 4,
    left_top = 5,
    right_top = 6,
    right_bottom = 7,
    left_bottom = 8,
};

const Layout = struct {
    count: u16,
    entries_at: usize,
    next: u32,
};

/// A reader of EXIF data. `bytes` starts at the TIFF header.
pub const Reader = struct {
    bytes: []const u8,
    order: ByteOrder,

    /// Reads the header. When `bytes` starts with `Exif\0\0` (the form in
    /// a JPEG APP1 segment), it skips those 6 bytes.
    pub fn init(input: []const u8) core.Error!Reader {
        var bytes = input;
        if (bytes.len >= 6 and std.mem.eql(u8, bytes[0..6], "Exif\x00\x00")) {
            bytes = bytes[6..];
        }
        if (bytes.len < 8) return error.CutShort;
        const order: ByteOrder = if (std.mem.eql(u8, bytes[0..2], "II"))
            .little
        else if (std.mem.eql(u8, bytes[0..2], "MM"))
            .big
        else
            return error.NotThisFormat;
        if (readU16(bytes[2..], order) != 42) return error.NotThisFormat;
        const ifd0 = readU32(bytes[4..], order);
        if (ifd0 < 8) return error.Corrupt;
        if (@as(u64, ifd0) > @as(u64, bytes.len)) return error.CutShort;
        return .{ .bytes = bytes, .order = order };
    }

    fn ifd0Offset(self: Reader) u32 {
        return readU32(self.bytes[4..], self.order);
    }

    fn checkOffset(self: Reader, offset: u32) core.Error!void {
        if (offset < 8) return error.Corrupt;
        if (@as(u64, offset) > @as(u64, self.bytes.len)) return error.CutShort;
    }

    fn layout(self: Reader, offset: u32) core.Error!Layout {
        try self.checkOffset(offset);
        const start = @as(u64, offset);
        if (start + 2 > @as(u64, self.bytes.len)) return error.CutShort;
        const count = readU16(self.bytes[@intCast(start)..], self.order);
        const entries_at = start + 2;
        const next_at = entries_at + @as(u64, count) * 12;
        if (next_at + 4 > @as(u64, self.bytes.len)) return error.CutShort;
        return .{
            .count = count,
            .entries_at = @intCast(entries_at),
            .next = readU32(self.bytes[@intCast(next_at)..], self.order),
        };
    }

    fn pointerOffset(self: Reader, parent: Ifd, tag: u16) core.Error!?u32 {
        const found = try self.find(parent, tag);
        const ptr = found orelse return null;
        if ((ptr.type != .long and ptr.type != .short) or ptr.count != 1) {
            return error.Corrupt;
        }
        const offset = ptr.uint(0) orelse return error.Corrupt;
        try self.checkOffset(offset);
        return offset;
    }

    fn ifdOffset(self: Reader, ifd: Ifd) core.Error!?u32 {
        if (self.bytes.len < 8) return error.CutShort;
        switch (ifd) {
            .ifd0 => return self.ifd0Offset(),
            .ifd1 => {
                const first = try self.layout(self.ifd0Offset());
                if (first.next == 0) return null;
                try self.checkOffset(first.next);
                return first.next;
            },
            .exif => return try self.pointerOffset(.ifd0, 0x8769),
            .gps => return try self.pointerOffset(.ifd0, 0x8825),
            .interop => {
                if (try self.ifdOffset(.exif) == null) return null;
                return try self.pointerOffset(.exif, 0xA005);
            },
        }
    }

    fn entryAt(self: Reader, lay: Layout, index: u16) core.Error!Entry {
        if (index >= lay.count) return error.Corrupt;
        const start = lay.entries_at + @as(usize, index) * 12;
        const raw = self.bytes[start..][0..12];
        const tag = readU16(raw[0..2], self.order);
        const raw_type = readU16(raw[2..4], self.order);
        const count = readU32(raw[4..8], self.order);
        const ty: Type = @fromBackingInt(@intCast(raw_type));
        const size = ty.size() orelse return .{
            .tag = tag,
            .type = ty,
            .count = count,
            .value = &.{},
            .order = self.order,
        };
        const total = @as(u64, count) * size;
        if (total > std.math.maxInt(u32)) return error.Corrupt;
        if (total <= 4) {
            return .{
                .tag = tag,
                .type = ty,
                .count = count,
                .value = raw[8..12][0..@intCast(total)],
                .order = self.order,
            };
        }
        const value_offset = readU32(raw[8..12], self.order);
        if (@as(u64, value_offset) + total > @as(u64, self.bytes.len)) {
            return error.CutShort;
        }
        return .{
            .tag = tag,
            .type = ty,
            .count = count,
            .value = self.bytes[value_offset..][0..@intCast(total)],
            .order = self.order,
        };
    }

    /// Checks all IFDs: each offset, each count, and each value, and that
    /// no IFD has the offset of another. Call it one time before the
    /// other functions when the input is hostile.
    pub fn validate(self: Reader) core.Error!void {
        const ifds = [5]Ifd{ .ifd0, .ifd1, .exif, .gps, .interop };
        var offsets: [5]u32 = undefined;
        var count: usize = 0;
        for (ifds) |ifd| {
            const maybe = try self.ifdOffset(ifd);
            const offset = maybe orelse continue;
            for (offsets[0..count]) |other| {
                if (other == offset) return error.Corrupt;
            }
            offsets[count] = offset;
            count += 1;
            const lay = try self.layout(offset);
            var i: u16 = 0;
            while (i < lay.count) : (i += 1) {
                _ = try self.entryAt(lay, i);
            }
            if (lay.next != 0) {
                if (lay.next < 8) return error.Corrupt;
                if (@as(u64, lay.next) > @as(u64, self.bytes.len)) {
                    return error.CutShort;
                }
            }
        }
    }

    /// The count of entries of an IFD. 0 when the file has no such IFD.
    pub fn entryCount(self: Reader, ifd: Ifd) core.Error!u16 {
        const offset = try self.ifdOffset(ifd) orelse return 0;
        const lay = try self.layout(offset);
        return lay.count;
    }

    /// Entry `index` of an IFD.
    pub fn entry(self: Reader, ifd: Ifd, index: u16) core.Error!Entry {
        const offset = try self.ifdOffset(ifd) orelse return error.Corrupt;
        const lay = try self.layout(offset);
        return self.entryAt(lay, index);
    }

    /// The first entry of an IFD with this tag, or null.
    pub fn find(self: Reader, ifd: Ifd, tag: u16) core.Error!?Entry {
        const offset = try self.ifdOffset(ifd) orelse return null;
        const lay = try self.layout(offset);
        var i: u16 = 0;
        while (i < lay.count) : (i += 1) {
            const item = try self.entryAt(lay, i);
            if (item.tag == tag) return item;
        }
        return null;
    }

    /// Tag 0x0112 of IFD0. Null when it is missing, is not one SHORT,
    /// or is not 1 to 8.
    pub fn orientation(self: Reader) core.Error!?Orientation {
        const found = try self.find(.ifd0, 0x0112);
        const item = found orelse return null;
        if (item.type != .short or item.count != 1) return null;
        const value = item.uint(0) orelse return null;
        if (value < 1 or value > 8) return null;
        return @fromBackingInt(@intCast(@as(u8, @intCast(value))));
    }
};

/// The name of a common tag of an IFD, as the EXIF standard writes it, or
/// null.
pub fn tagName(ifd: Ifd, tag: u16) ?[]const u8 {
    return switch (ifd) {
        .ifd0, .ifd1 => switch (tag) {
            0x0100 => "ImageWidth",
            0x0101 => "ImageLength",
            0x0102 => "BitsPerSample",
            0x0103 => "Compression",
            0x010E => "ImageDescription",
            0x010F => "Make",
            0x0110 => "Model",
            0x0112 => "Orientation",
            0x011A => "XResolution",
            0x011B => "YResolution",
            0x0128 => "ResolutionUnit",
            0x0131 => "Software",
            0x0132 => "DateTime",
            0x013B => "Artist",
            0x0201 => "JPEGInterchangeFormat",
            0x0202 => "JPEGInterchangeFormatLength",
            0x0213 => "YCbCrPositioning",
            0x8298 => "Copyright",
            0x8769 => "ExifIFDPointer",
            0x8825 => "GPSInfoIFDPointer",
            else => null,
        },
        .exif => switch (tag) {
            0x829A => "ExposureTime",
            0x829D => "FNumber",
            0x8822 => "ExposureProgram",
            0x8827 => "PhotographicSensitivity",
            0x9000 => "ExifVersion",
            0x9003 => "DateTimeOriginal",
            0x9004 => "DateTimeDigitized",
            0x9201 => "ShutterSpeedValue",
            0x9202 => "ApertureValue",
            0x9204 => "ExposureBiasValue",
            0x9207 => "MeteringMode",
            0x9209 => "Flash",
            0x920A => "FocalLength",
            0x927C => "MakerNote",
            0x9286 => "UserComment",
            0xA000 => "FlashpixVersion",
            0xA001 => "ColorSpace",
            0xA002 => "PixelXDimension",
            0xA003 => "PixelYDimension",
            0xA005 => "InteroperabilityIFDPointer",
            0xA402 => "ExposureMode",
            0xA403 => "WhiteBalance",
            0xA405 => "FocalLengthIn35mmFilm",
            0xA406 => "SceneCaptureType",
            0xA434 => "LensModel",
            else => null,
        },
        .gps => switch (tag) {
            0x0000 => "GPSVersionID",
            0x0001 => "GPSLatitudeRef",
            0x0002 => "GPSLatitude",
            0x0003 => "GPSLongitudeRef",
            0x0004 => "GPSLongitude",
            0x0005 => "GPSAltitudeRef",
            0x0006 => "GPSAltitude",
            0x0007 => "GPSTimeStamp",
            0x001D => "GPSDateStamp",
            else => null,
        },
        .interop => switch (tag) {
            0x0001 => "InteroperabilityIndex",
            else => null,
        },
    };
}

const TestBlock = struct {
    data: [256]u8 = undefined,
    len: usize = 0,

    fn slice(self: *const TestBlock) []const u8 {
        return self.data[0..self.len];
    }
};

const TestWriter = struct {
    block: TestBlock = .{},
    order: ByteOrder,

    fn write16(self: *TestWriter, value: u16) void {
        const at = self.block.len;
        switch (self.order) {
            .little => std.mem.writeInt(u16, self.block.data[at..][0..2], value, .little),
            .big => std.mem.writeInt(u16, self.block.data[at..][0..2], value, .big),
        }
        self.block.len += 2;
    }

    fn write32(self: *TestWriter, value: u32) void {
        const at = self.block.len;
        switch (self.order) {
            .little => std.mem.writeInt(u32, self.block.data[at..][0..4], value, .little),
            .big => std.mem.writeInt(u32, self.block.data[at..][0..4], value, .big),
        }
        self.block.len += 4;
    }

    fn bytes(self: *TestWriter, values: []const u8) void {
        @memcpy(self.block.data[self.block.len..][0..values.len], values);
        self.block.len += values.len;
    }
};

fn store16(block: *TestBlock, at: usize, value: u16, order: ByteOrder) void {
    switch (order) {
        .little => std.mem.writeInt(u16, block.data[at..][0..2], value, .little),
        .big => std.mem.writeInt(u16, block.data[at..][0..2], value, .big),
    }
}

fn store32(block: *TestBlock, at: usize, value: u32, order: ByteOrder) void {
    switch (order) {
        .little => std.mem.writeInt(u32, block.data[at..][0..4], value, .little),
        .big => std.mem.writeInt(u32, block.data[at..][0..4], value, .big),
    }
}

fn makeBlock(order: ByteOrder, prefix: bool) TestBlock {
    var w = TestWriter{ .order = order };
    if (prefix) w.bytes("Exif\x00\x00");
    w.bytes(if (order == .little) "II" else "MM");
    w.write16(42);
    w.write32(8);
    w.write16(5);
    w.write16(0x0112);
    w.write16(3);
    w.write32(1);
    w.write16(6);
    w.write16(0);
    w.write16(0x010F);
    w.write16(2);
    w.write32(4);
    w.bytes("Cam\x00");
    w.write16(0x0110);
    w.write16(2);
    w.write32(8);
    w.write32(122);
    w.write16(0x011A);
    w.write16(5);
    w.write32(1);
    w.write32(130);
    w.write16(0x8769);
    w.write16(4);
    w.write32(1);
    w.write32(92);
    w.write32(74);
    w.write16(1);
    w.write16(0x0100);
    w.write16(4);
    w.write32(1);
    w.write32(160);
    w.write32(0);
    w.write16(2);
    w.write16(0x829A);
    w.write16(5);
    w.write32(1);
    w.write32(138);
    w.write16(0x9204);
    w.write16(10);
    w.write32(1);
    w.write32(146);
    w.write32(0);
    w.bytes("Model X\x00");
    w.write32(72);
    w.write32(1);
    w.write32(1);
    w.write32(250);
    w.write32(@bitCast(@as(i32, -1)));
    w.write32(3);
    return w.block;
}

fn expectSameEntry(a: Entry, b: Entry) !void {
    try std.testing.expectEqual(a.tag, b.tag);
    try std.testing.expectEqual(a.type, b.type);
    try std.testing.expectEqual(a.count, b.count);
    try std.testing.expectEqual(a.order, b.order);
    try std.testing.expectEqualSlices(u8, a.value, b.value);
}

test "exif: one block in each byte order" {
    for ([_]ByteOrder{ .little, .big }) |order| {
        const block = makeBlock(order, false);
        const r = try Reader.init(block.slice());
        try r.validate();
        try std.testing.expectEqual(@as(u16, 5), try r.entryCount(.ifd0));
        try std.testing.expectEqual(@as(u16, 1), try r.entryCount(.ifd1));
        try std.testing.expectEqual(@as(u16, 2), try r.entryCount(.exif));
        try std.testing.expectEqual(@as(u16, 0), try r.entryCount(.gps));
        try std.testing.expectEqual(@as(u16, 0), try r.entryCount(.interop));
        try std.testing.expectEqual(Orientation.right_top, (try r.orientation()).?);

        const make = (try r.find(.ifd0, 0x010F)).?;
        try std.testing.expectEqualStrings("Cam", make.ascii().?);
        try std.testing.expectEqualSlices(u8, "Cam\x00", make.value);
        const model = (try r.find(.ifd0, 0x0110)).?;
        try std.testing.expectEqualStrings("Model X", model.ascii().?);
        const xres = (try r.find(.ifd0, 0x011A)).?;
        try std.testing.expectEqual(Rational{ .num = 72, .den = 1 }, xres.rational(0).?);
        const exposure = (try r.find(.exif, 0x829A)).?;
        try std.testing.expectEqual(Rational{ .num = 1, .den = 250 }, exposure.rational(0).?);
        const bias = (try r.find(.exif, 0x9204)).?;
        try std.testing.expectEqual(SRational{ .num = -1, .den = 3 }, bias.srational(0).?);
        const width = (try r.find(.ifd1, 0x0100)).?;
        try std.testing.expectEqual(@as(u32, 160), width.uint(0).?);
    }
}

test "exif: the Exif prefix gives the same entries" {
    const ifds = [5]Ifd{ .ifd0, .ifd1, .exif, .gps, .interop };
    for ([_]ByteOrder{ .little, .big }) |order| {
        const plain = makeBlock(order, false);
        const wrapped = makeBlock(order, true);
        const a = try Reader.init(plain.slice());
        const b = try Reader.init(wrapped.slice());
        try b.validate();
        try std.testing.expectEqual(Orientation.right_top, (try b.orientation()).?);
        for (ifds) |ifd| {
            const count = try a.entryCount(ifd);
            try std.testing.expectEqual(count, try b.entryCount(ifd));
            var i: u16 = 0;
            while (i < count) : (i += 1) {
                try expectSameEntry(try a.entry(ifd, i), try b.entry(ifd, i));
            }
        }
    }
}

test "exif: a missing tag and a missing IFD" {
    for ([_]ByteOrder{ .little, .big }) |order| {
        const block = makeBlock(order, false);
        const r = try Reader.init(block.slice());
        try std.testing.expect((try r.find(.ifd0, 0x1234)) == null);
        try std.testing.expectEqual(@as(u16, 0), try r.entryCount(.gps));
        try std.testing.expect((try r.find(.gps, 0x0002)) == null);
        try std.testing.expectError(error.Corrupt, r.entry(.gps, 0));
    }
}

test "exif: gps and interop pointers" {
    for ([_]ByteOrder{ .little, .big }) |order| {
        var w = TestWriter{ .order = order };
        w.bytes(if (order == .little) "II" else "MM");
        w.write16(42);
        w.write32(8);
        w.write16(3);
        w.write16(0x8769);
        w.write16(4);
        w.write32(1);
        w.write32(50);
        w.write16(0x8825);
        w.write16(4);
        w.write32(1);
        w.write32(68);
        w.write16(0x010F);
        w.write16(2);
        w.write32(4);
        w.bytes("Cam\x00");
        w.write32(0);
        w.write16(1);
        w.write16(0xA005);
        w.write16(4);
        w.write32(1);
        w.write32(86);
        w.write32(0);
        w.write16(1);
        w.write16(0x0001);
        w.write16(2);
        w.write32(2);
        w.bytes("N\x00\x00\x00");
        w.write32(0);
        w.write16(1);
        w.write16(0x0001);
        w.write16(2);
        w.write32(4);
        w.bytes("R98\x00");
        w.write32(0);
        const r = try Reader.init(w.block.slice());
        try r.validate();
        try std.testing.expectEqual(@as(u16, 1), try r.entryCount(.gps));
        try std.testing.expectEqual(@as(u16, 1), try r.entryCount(.interop));
        const lat = (try r.find(.gps, 0x0001)).?;
        try std.testing.expectEqualStrings("N", lat.ascii().?);
        const index = (try r.find(.interop, 0x0001)).?;
        try std.testing.expectEqualStrings("R98", index.ascii().?);
        try std.testing.expectEqualStrings(
            "InteroperabilityIndex",
            tagName(.interop, 0x0001).?,
        );
    }
}

test "exif: orientation must be one SHORT from 1 to 8" {
    for ([_]ByteOrder{ .little, .big }) |order| {
        var block = makeBlock(order, false);
        store16(&block, 18, 0, order);
        var r = try Reader.init(block.slice());
        try std.testing.expect((try r.orientation()) == null);
        store16(&block, 18, 9, order);
        r = try Reader.init(block.slice());
        try std.testing.expect((try r.orientation()) == null);
        store16(&block, 12, 4, order);
        store32(&block, 18, 6, order);
        r = try Reader.init(block.slice());
        try std.testing.expect((try r.orientation()) == null);
        store16(&block, 12, 3, order);
        store32(&block, 14, 2, order);
        r = try Reader.init(block.slice());
        try std.testing.expect((try r.orientation()) == null);
    }
}

test "exif: a loop of IFD offsets ends" {
    for ([_]ByteOrder{ .little, .big }) |order| {
        var block = makeBlock(order, false);
        store32(&block, 70, 8, order);
        const r = try Reader.init(block.slice());
        try std.testing.expectError(error.Corrupt, r.validate());
        try std.testing.expectEqual(@as(u16, 5), try r.entryCount(.ifd1));
        const item = try r.entry(.ifd1, 4);
        try std.testing.expectEqual(@as(u16, 0x8769), item.tag);
    }
}

test "exif: an Exif pointer to IFD0 is corrupt" {
    for ([_]ByteOrder{ .little, .big }) |order| {
        var block = makeBlock(order, false);
        store32(&block, 66, 8, order);
        const r = try Reader.init(block.slice());
        try std.testing.expectError(error.Corrupt, r.validate());
        try std.testing.expectEqual(@as(u16, 5), try r.entryCount(.exif));
    }
}

test "exif: a bad IFD0 offset" {
    for ([_]ByteOrder{ .little, .big }) |order| {
        var block = makeBlock(order, false);
        store32(&block, 4, 4, order);
        try std.testing.expectError(error.Corrupt, Reader.init(block.slice()));
        store32(&block, 4, 1000, order);
        try std.testing.expectError(error.CutShort, Reader.init(block.slice()));
        store32(&block, 4, 0xFFFFFFFF, order);
        try std.testing.expectError(error.CutShort, Reader.init(block.slice()));
    }
}

test "exif: an entry count past the data is cut short" {
    for ([_]ByteOrder{ .little, .big }) |order| {
        var w = TestWriter{ .order = order };
        w.bytes(if (order == .little) "II" else "MM");
        w.write16(42);
        w.write32(8);
        w.write16(0xFFFF);
        while (w.block.len < 30) w.bytes(&.{0});
        const r = try Reader.init(w.block.slice());
        try std.testing.expectError(error.CutShort, r.validate());
        try std.testing.expectError(error.CutShort, r.entryCount(.ifd0));
    }
}

test "exif: a value offset past the data is cut short" {
    for ([_]ByteOrder{ .little, .big }) |order| {
        var w = TestWriter{ .order = order };
        w.bytes(if (order == .little) "II" else "MM");
        w.write16(42);
        w.write32(8);
        w.write16(1);
        w.write16(0x0001);
        w.write16(1);
        w.write32(100);
        w.write32(0xFFFFFFF0);
        w.write32(0);
        const r = try Reader.init(w.block.slice());
        try std.testing.expectError(error.CutShort, r.validate());
        try std.testing.expectError(error.CutShort, r.entry(.ifd0, 0));
    }
}

test "exif: a value size overflow is corrupt" {
    for ([_]ByteOrder{ .little, .big }) |order| {
        var w = TestWriter{ .order = order };
        w.bytes(if (order == .little) "II" else "MM");
        w.write16(42);
        w.write32(8);
        w.write16(1);
        w.write16(0x0001);
        w.write16(4);
        w.write32(0x40000001);
        w.write32(0);
        w.write32(0);
        const r = try Reader.init(w.block.slice());
        try std.testing.expectError(error.Corrupt, r.validate());
        try std.testing.expectError(error.Corrupt, r.entry(.ifd0, 0));
    }
}

test "exif: an unknown type is valid and has no value" {
    for ([_]ByteOrder{ .little, .big }) |order| {
        var w = TestWriter{ .order = order };
        w.bytes(if (order == .little) "II" else "MM");
        w.write16(42);
        w.write32(8);
        w.write16(2);
        w.write16(0x0001);
        w.write16(13);
        w.write32(1);
        w.write32(0x12345678);
        w.write16(0x0002);
        w.write16(0);
        w.write32(1);
        w.write32(0x12345678);
        w.write32(0);
        const r = try Reader.init(w.block.slice());
        try r.validate();
        const a = try r.entry(.ifd0, 0);
        try std.testing.expectEqual(@as(usize, 0), a.value.len);
        try std.testing.expect(a.uint(0) == null);
        try std.testing.expect(a.type.size() == null);
        const b = try r.entry(.ifd0, 1);
        try std.testing.expectEqual(@as(usize, 0), b.value.len);
        try std.testing.expect(b.uint(0) == null);
        try std.testing.expect(b.type.size() == null);
    }
}

test "exif: header errors" {
    const full = [8]u8{ 'I', 'I', '*', 0x00, 0x08, 0x00, 0x00, 0x00 };
    for (0..8) |len| {
        try std.testing.expectError(error.CutShort, Reader.init(full[0..len]));
    }
    var wrong = full;
    wrong[0] = 'X';
    wrong[1] = 'X';
    try std.testing.expectError(error.NotThisFormat, Reader.init(&wrong));
    var magic = full;
    magic[2] = 43;
    try std.testing.expectError(error.NotThisFormat, Reader.init(&magic));
    const big = [8]u8{ 'M', 'M', 0x00, '*', 0x00, 0x00, 0x00, 0x08 };
    _ = try Reader.init(&big);
}

fn touchAll(r: Reader) void {
    const ifds = [5]Ifd{ .ifd0, .ifd1, .exif, .gps, .interop };
    for (ifds) |ifd| {
        const n = r.entryCount(ifd) catch continue;
        var i: u16 = 0;
        while (i < n) : (i += 1) {
            const e = r.entry(ifd, i) catch continue;
            var k: u32 = 0;
            while (k < @min(e.count, 4)) : (k += 1) {
                _ = e.uint(k);
                _ = e.rational(k);
                _ = e.srational(k);
            }
            _ = e.uint(e.count);
            _ = e.ascii();
            _ = tagName(ifd, e.tag);
        }
        _ = r.find(ifd, 0x0112) catch {};
    }
    _ = r.orientation() catch {};
}

test "exif: a cut at each byte never crashes" {
    for ([_]ByteOrder{ .little, .big }) |order| {
        const block = makeBlock(order, false);
        for (0..block.len) |len| {
            if (Reader.init(block.slice()[0..len])) |r| {
                r.validate() catch {};
                touchAll(r);
            } else |_| {}
        }
        const r = try Reader.init(block.slice());
        try r.validate();
    }
}

test "exif: tag names" {
    try std.testing.expectEqualStrings("Orientation", tagName(.ifd0, 0x0112).?);
    try std.testing.expectEqualStrings("GPSLatitude", tagName(.gps, 0x0002).?);
    try std.testing.expect(tagName(.ifd0, 0x1234) == null);
}

test "exif: an ASCII value with no zero byte" {
    for ([_]ByteOrder{ .little, .big }) |order| {
        var w = TestWriter{ .order = order };
        w.bytes(if (order == .little) "II" else "MM");
        w.write16(42);
        w.write32(8);
        w.write16(1);
        w.write16(0x010E);
        w.write16(2);
        w.write32(4);
        w.bytes("ABCD");
        w.write32(0);
        const r = try Reader.init(w.block.slice());
        try r.validate();
        const item = (try r.find(.ifd0, 0x010E)).?;
        try std.testing.expectEqualStrings("ABCD", item.ascii().?);
    }
}

test "exif: an odd offset and an IFD with no entries" {
    for ([_]ByteOrder{ .little, .big }) |order| {
        var w = TestWriter{ .order = order };
        w.bytes(if (order == .little) "II" else "MM");
        w.write16(42);
        w.write32(9);
        w.bytes(&.{0});
        w.write16(0);
        w.write32(0);
        const r = try Reader.init(w.block.slice());
        try r.validate();
        try std.testing.expectEqual(@as(u16, 0), try r.entryCount(.ifd0));
        try std.testing.expect((try r.find(.ifd0, 0x0112)) == null);
        try std.testing.expect((try r.orientation()) == null);
    }
}

test "exif: mutated input never crashes" {
    const blocks = [2]TestBlock{ makeBlock(.little, false), makeBlock(.big, false) };
    var prng = std.Random.DefaultPrng.init(0x9E3779B97F4A7C15);
    const random = prng.random();
    var data: [256]u8 = undefined;
    for (0..4000) |_| {
        const block = &blocks[random.uintLessThan(usize, 2)];
        const len = random.uintLessThan(usize, block.len + 1);
        @memcpy(data[0..len], block.slice()[0..len]);
        if (len > 0) {
            const changes = random.uintLessThan(usize, 4);
            for (0..changes) |_| {
                const at = random.uintLessThan(usize, len);
                data[at] ^= random.int(u8);
            }
            // Point an offset or a count at a small value, so that the
            // walk reaches other places of the block.
            if (len >= 12 and random.boolean()) {
                const at = 8 + random.uintLessThan(usize, len - 11);
                data[at] = random.uintLessThan(u8, @intCast(@min(len, 255)));
                data[at + 1] = 0;
                data[at + 2] = 0;
                data[at + 3] = 0;
                if (block.data[0] == 'M') std.mem.reverse(u8, data[at..][0..4]);
            }
        }
        if (Reader.init(data[0..len])) |r| {
            r.validate() catch {};
            touchAll(r);
        } else |_| {}
    }
}
