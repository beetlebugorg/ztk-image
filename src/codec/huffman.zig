//! The bit reader and the canonical Huffman decoder of DEFLATE (RFC 1951).
//! The reader takes bits from the low bit of each byte, as section 3.1.1
//! says, and joins a list of byte slices into one stream. The decoder
//! builds the canonical codes from the code lengths. It reads one bit at a
//! time and uses the count of codes of each length to find the symbol.
// SPDX-License-Identifier: MIT

const std = @import("std");
const core = @import("../core/core.zig");

/// Reads bits from a list of byte slices, as if the slices were one
/// stream. The first bit is the low bit of the first byte (RFC 1951,
/// section 3.1.1).
pub const BitReader = struct {
    parts: []const []const u8,
    part_index: usize = 0,
    byte_index: usize = 0,
    bit_index: u4 = 0,
    bytes_read: u64 = 0,

    /// Starts a reader at the first bit of the first non-empty slice.
    pub fn init(parts: []const []const u8) BitReader {
        var self = BitReader{ .parts = parts };
        self.skipEmpty();
        return self;
    }

    /// Reads `n` bits, 0 <= n <= 16. The first bit read is bit 0 of the
    /// result. Gives error.CutShort at the end of the input.
    pub fn readBits(self: *BitReader, n: u5) core.Error!u16 {
        std.debug.assert(n <= 16);
        var result: u16 = 0;
        var shift: u5 = 0;
        var left = n;
        while (left > 0) {
            self.skipEmpty();
            if (self.part_index >= self.parts.len) return error.CutShort;
            if (self.bit_index == 0) self.bytes_read += 1;
            const byte = self.parts[self.part_index][self.byte_index];
            const available: u5 = 8 - @as(u5, self.bit_index);
            const take = @min(available, left);
            const mask: u16 = (@as(u16, 1) << @intCast(take)) - 1;
            const chunk = (@as(u16, byte) >> @intCast(self.bit_index)) & mask;
            result |= chunk << @intCast(shift);
            self.bit_index += @intCast(take);
            left -= take;
            shift += take;
            if (self.bit_index == 8) {
                self.bit_index = 0;
                self.byte_index += 1;
            }
        }
        return result;
    }

    /// Drops the bits up to the next byte boundary.
    pub fn alignToByte(self: *BitReader) void {
        if (self.bit_index != 0) {
            self.bit_index = 0;
            self.byte_index += 1;
            self.skipEmpty();
        }
    }

    /// Copies whole bytes. The reader must be on a byte boundary.
    pub fn readBytes(self: *BitReader, out: []u8) core.Error!void {
        std.debug.assert(self.bit_index == 0);
        var rest = out;
        while (rest.len > 0) {
            self.skipEmpty();
            if (self.part_index >= self.parts.len) return error.CutShort;
            const available = self.parts[self.part_index].len - self.byte_index;
            const take = @min(available, rest.len);
            const source = self.parts[self.part_index][self.byte_index..][0..take];
            @memcpy(rest[0..take], source);
            self.byte_index += take;
            self.bytes_read += take;
            rest = rest[take..];
        }
    }

    /// The count of whole bytes read so far, a partly read byte included.
    pub fn bytesRead(self: BitReader) u64 {
        return self.bytes_read;
    }

    fn skipEmpty(self: *BitReader) void {
        while (self.part_index < self.parts.len and
            self.byte_index >= self.parts[self.part_index].len)
        {
            self.part_index += 1;
            self.byte_index = 0;
            self.bit_index = 0;
        }
    }
};

/// The most bits of one DEFLATE code.
pub const max_bits = 15;

/// The use of a Huffman code. The rule for an incomplete code depends on it.
pub const Kind = enum { code_lengths, literals, distances };

/// A canonical Huffman code: the count of codes of each length and the
/// symbols in the order of their codes.
pub const Huffman = struct {
    counts: [max_bits + 1]u16 = @splat(0),
    symbols: [288]u16 = @splat(0),

    /// Makes the code from the code length of each symbol.
    pub fn init(lengths: []const u8, kind: Kind) core.Error!Huffman {
        if (lengths.len > 288) return error.Corrupt;
        var self = Huffman{};
        var total: usize = 0;
        for (lengths) |len| {
            if (len > max_bits) return error.Corrupt;
            if (len != 0) {
                self.counts[len] += 1;
                total += 1;
            }
        }

        var left: i32 = 1;
        for (1..max_bits + 1) |bits| {
            left = left * 2 - @as(i32, self.counts[bits]);
            if (left < 0) return error.Corrupt;
        }

        if (total == 0) {
            return switch (kind) {
                .distances => self,
                .literals, .code_lengths => error.Corrupt,
            };
        }
        if (left > 0) {
            const one_code = total == 1 and self.counts[1] == 1;
            switch (kind) {
                .code_lengths => return error.Corrupt,
                .literals, .distances => if (!one_code) return error.Corrupt,
            }
        }

        var offsets: [max_bits + 1]u16 = @splat(0);
        for (1..max_bits) |bits| {
            offsets[bits + 1] = offsets[bits] + self.counts[bits];
        }
        for (lengths, 0..) |len, symbol| {
            if (len != 0) {
                self.symbols[offsets[len]] = @intCast(symbol);
                offsets[len] += 1;
            }
        }
        return self;
    }

    /// Reads one symbol.
    pub fn decode(self: *const Huffman, reader: *BitReader) core.Error!u16 {
        var total: usize = 0;
        for (self.counts) |count| total += count;
        if (total == 0) return error.Corrupt;

        var code: u32 = 0;
        var first: u32 = 0;
        var index: usize = 0;
        for (1..max_bits + 1) |len| {
            code = (code << 1) | try reader.readBits(1);
            const count = self.counts[len];
            const offset = code - first;
            if (offset < count) return self.symbols[index + offset];
            index += count;
            if (index == total) return error.Corrupt;
            first = (first + count) << 1;
        }
        return error.Corrupt;
    }
};

test "huffman: the example of RFC 1951 section 3.2.2" {
    const lengths = [_]u8{ 3, 3, 3, 3, 3, 2, 4, 4 };
    const h = try Huffman.init(&lengths, .literals);
    var reader = BitReader.init(&.{&.{ 0xE8, 0x01 }});
    try std.testing.expectEqual(@as(u16, 5), try h.decode(&reader));
    try std.testing.expectEqual(@as(u16, 0), try h.decode(&reader));
    try std.testing.expectEqual(@as(u16, 7), try h.decode(&reader));
}

test "huffman: empty slices between parts" {
    const lengths = [_]u8{ 3, 3, 3, 3, 3, 2, 4, 4 };
    const h = try Huffman.init(&lengths, .literals);
    const parts = [_][]const u8{ &.{0xE8}, &.{}, &.{0x01} };
    var reader = BitReader.init(&parts);
    try std.testing.expectEqual(@as(u16, 5), try h.decode(&reader));
    try std.testing.expectEqual(@as(u16, 0), try h.decode(&reader));
    try std.testing.expectEqual(@as(u16, 7), try h.decode(&reader));
}

test "bit reader: read bits and cut short" {
    var reader = BitReader.init(&.{&.{ 0xB4, 0xFF }});
    try std.testing.expectEqual(@as(u16, 4), try reader.readBits(3));
    try std.testing.expectEqual(@as(u16, 22), try reader.readBits(5));
    try std.testing.expectEqual(@as(u16, 15), try reader.readBits(4));
    try std.testing.expectError(error.CutShort, reader.readBits(5));
}

test "bit reader: 16 bits across three parts" {
    const parts = [_][]const u8{ &.{0x34}, &.{0x12}, &.{0xFF} };
    var reader = BitReader.init(&parts);
    try std.testing.expectEqual(@as(u16, 0x1234), try reader.readBits(16));
}

test "bit reader: align and read bytes" {
    var reader = BitReader.init(&.{&.{ 0xFF, 0xAB, 0xCD }});
    try std.testing.expectEqual(@as(u16, 7), try reader.readBits(3));
    reader.alignToByte();
    var out: [2]u8 = undefined;
    try reader.readBytes(&out);
    try std.testing.expectEqualSlices(u8, &.{ 0xAB, 0xCD }, &out);
    try std.testing.expectEqual(@as(u64, 3), reader.bytesRead());
}

test "huffman: over-subscribed for each kind" {
    const lengths = [_]u8{ 1, 1, 1 };
    try std.testing.expectError(error.Corrupt, Huffman.init(&lengths, .code_lengths));
    try std.testing.expectError(error.Corrupt, Huffman.init(&lengths, .literals));
    try std.testing.expectError(error.Corrupt, Huffman.init(&lengths, .distances));
}

test "huffman: incomplete for each kind" {
    const lengths = [_]u8{ 1, 2 };
    try std.testing.expectError(error.Corrupt, Huffman.init(&lengths, .code_lengths));
    try std.testing.expectError(error.Corrupt, Huffman.init(&lengths, .literals));
    try std.testing.expectError(error.Corrupt, Huffman.init(&lengths, .distances));
}

test "huffman: one code of one bit" {
    const lengths = [_]u8{ 0, 1 };
    try std.testing.expectError(error.Corrupt, Huffman.init(&lengths, .code_lengths));
    _ = try Huffman.init(&lengths, .literals);
    const h = try Huffman.init(&lengths, .distances);

    var zero = BitReader.init(&.{&.{0x00}});
    try std.testing.expectEqual(@as(u16, 1), try h.decode(&zero));
    var one = BitReader.init(&.{&.{ 0x01, 0x00 }});
    try std.testing.expectError(error.Corrupt, h.decode(&one));
}

test "huffman: no code" {
    const lengths: [19]u8 = @splat(0);
    try std.testing.expectError(error.Corrupt, Huffman.init(&lengths, .literals));
    try std.testing.expectError(error.Corrupt, Huffman.init(&lengths, .code_lengths));
    const h = try Huffman.init(&lengths, .distances);
    var empty = BitReader.init(&.{});
    try std.testing.expectError(error.Corrupt, h.decode(&empty));
    var reader = BitReader.init(&.{&.{ 0x00, 0x00 }});
    try std.testing.expectError(error.Corrupt, h.decode(&reader));
}

test "huffman: a length over 15 and too many lengths" {
    var lengths: [288]u8 = @splat(0);
    lengths[0] = 16;
    try std.testing.expectError(error.Corrupt, Huffman.init(&lengths, .code_lengths));
    try std.testing.expectError(error.Corrupt, Huffman.init(&lengths, .literals));
    try std.testing.expectError(error.Corrupt, Huffman.init(&lengths, .distances));

    const too_many: [289]u8 = @splat(0);
    try std.testing.expectError(error.Corrupt, Huffman.init(&too_many, .distances));
}

test "huffman: a code cut after one byte" {
    const lengths = [_]u8{ 3, 3, 3, 3, 3, 2, 4, 4 };
    const h = try Huffman.init(&lengths, .literals);
    var reader = BitReader.init(&.{&.{0xE8}});
    try std.testing.expectEqual(@as(u16, 5), try h.decode(&reader));
    try std.testing.expectEqual(@as(u16, 0), try h.decode(&reader));
    try std.testing.expectError(error.CutShort, h.decode(&reader));
}

const TestBitWriter = struct {
    bytes: []u8,
    bit_len: usize = 0,

    fn writeBit(self: *TestBitWriter, bit: u1) void {
        const index = self.bit_len / 8;
        if (self.bit_len % 8 == 0) self.bytes[index] = 0;
        self.bytes[index] |= @as(u8, bit) << @intCast(self.bit_len % 8);
        self.bit_len += 1;
    }

    fn writeCode(self: *TestBitWriter, code: u16, len: u8) void {
        var i = len;
        while (i > 0) {
            i -= 1;
            self.writeBit(@intCast((code >> @intCast(i)) & 1));
        }
    }
};

test "huffman: the fixed literal code of RFC 1951 section 3.2.6" {
    var lengths: [288]u8 = undefined;
    for (0..288) |symbol| {
        lengths[symbol] = switch (symbol) {
            0...143 => 8,
            144...255 => 9,
            256...279 => 7,
            else => 8,
        };
    }
    const h = try Huffman.init(&lengths, .literals);

    var counts: [max_bits + 1]u16 = @splat(0);
    for (lengths) |len| counts[len] += 1;
    var next_code: [max_bits + 1]u16 = @splat(0);
    var code: u16 = 0;
    for (1..max_bits + 1) |bits| {
        code = (code + counts[bits - 1]) << 1;
        next_code[bits] = code;
    }
    try std.testing.expectEqual(@as(u16, 0b00110000), next_code[lengths[0]]);
    try std.testing.expectEqual(@as(u16, 0), next_code[lengths[256]]);

    var storage: [299]u8 = undefined;
    var writer = TestBitWriter{ .bytes = &storage };
    for (lengths, 0..) |len, symbol| {
        const canonical = next_code[len];
        next_code[len] += 1;
        if (symbol == 0) {
            try std.testing.expectEqual(@as(u16, 0b00110000), canonical);
        }
        if (symbol == 256) {
            try std.testing.expectEqual(@as(u16, 0), canonical);
        }
        writer.writeCode(canonical, len);
    }

    const bytes = storage[0 .. (writer.bit_len + 7) / 8];
    var reader = BitReader.init(&.{bytes});
    for (0..288) |symbol| {
        try std.testing.expectEqual(@as(u16, @intCast(symbol)), try h.decode(&reader));
    }
}

test "huffman: random lengths and random bits never crash" {
    var prng = std.Random.DefaultPrng.init(0x48554646);
    const random = prng.random();
    var lengths: [289]u8 = undefined;
    var bytes: [64]u8 = undefined;
    const kinds = [_]Kind{ .code_lengths, .literals, .distances };
    for (0..3000) |_| {
        const len = random.uintAtMost(usize, lengths.len);
        const top = random.uintAtMost(u8, 16);
        for (lengths[0..len]) |*l| {
            l.* = if (random.boolean()) 0 else random.uintAtMost(u8, top);
        }
        random.bytes(&bytes);
        const cut = random.uintAtMost(usize, bytes.len);
        const kind = kinds[random.uintLessThan(usize, kinds.len)];
        const h = Huffman.init(lengths[0..len], kind) catch continue;
        var reader = BitReader.init(&.{bytes[0..cut]});
        var decoded: usize = 0;
        while (h.decode(&reader)) |symbol| {
            try std.testing.expect(symbol < len);
            try std.testing.expect(lengths[symbol] != 0);
            decoded += 1;
            try std.testing.expect(decoded <= cut * 8);
        } else |_| {}
    }
}

test "huffman: random complete codes decode what a writer wrote" {
    var prng = std.Random.DefaultPrng.init(0x434F4445);
    const random = prng.random();
    for (0..300) |_| {
        // Split leaves of a full tree until it has `leaves` leaves.
        const leaves = random.intRangeAtMost(usize, 2, 288);
        var depths: [288]u8 = undefined;
        depths[0] = 1;
        depths[1] = 1;
        var count: usize = 2;
        while (count < leaves) {
            const at = random.uintLessThan(usize, count);
            if (depths[at] == max_bits) continue;
            depths[at] += 1;
            depths[count] = depths[at];
            count += 1;
        }
        var lengths: [288]u8 = @splat(0);
        var order: [288]u16 = undefined;
        for (&order, 0..) |*o, i| o.* = @intCast(i);
        random.shuffle(u16, &order);
        for (depths[0..count], 0..) |d, i| lengths[order[i]] = d;

        const h = try Huffman.init(&lengths, .code_lengths);

        var counts: [max_bits + 1]u16 = @splat(0);
        for (lengths) |l| counts[l] += 1;
        counts[0] = 0;
        var next_code: [max_bits + 1]u16 = @splat(0);
        var code: u16 = 0;
        for (1..max_bits + 1) |bits| {
            code = (code + counts[bits - 1]) << 1;
            next_code[bits] = code;
        }
        var codes: [288]u16 = undefined;
        for (lengths, 0..) |l, symbol| {
            if (l == 0) continue;
            codes[symbol] = next_code[l];
            next_code[l] += 1;
        }

        var symbols: [200]u16 = undefined;
        var storage: [200 * max_bits / 8 + 1]u8 = undefined;
        var writer = TestBitWriter{ .bytes = &storage };
        for (&symbols) |*s| {
            s.* = order[random.uintLessThan(usize, count)];
            writer.writeCode(codes[s.*], lengths[s.*]);
        }
        var reader = BitReader.init(&.{storage[0 .. (writer.bit_len + 7) / 8]});
        for (symbols) |s| try std.testing.expectEqual(s, try h.decode(&reader));
    }
}
