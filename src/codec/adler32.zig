//! The Adler-32 of RFC 1950, section 8.2: two sums modulo 65521, with the
//! start value 1. An update adds each byte to `a`, then adds `a` to `b`.
//! It computes the modulo after each block of at most 5552 bytes. With 5552
//! bytes, the sums of `u32` cannot overflow.
// SPDX-License-Identifier: MIT

const std = @import("std");

const mod = 65521;

/// The largest block of bytes whose sums fit in `u32`.
const max_block = 5552;

/// The Adler-32 of RFC 1950, section 8.2.
pub const Adler32 = struct {
    /// The low sum.
    a: u32 = 1,
    /// The high sum.
    b: u32 = 0,

    /// Adds bytes to the checksum.
    pub fn update(self: *Adler32, bytes: []const u8) void {
        var a = self.a;
        var b = self.b;
        var rest = bytes;
        while (rest.len > 0) {
            const len = @min(rest.len, max_block);
            for (rest[0..len]) |byte| {
                a += byte;
                b += a;
            }
            a %= mod;
            b %= mod;
            rest = rest[len..];
        }
        self.a = a;
        self.b = b;
    }

    /// Gives `b << 16 | a`. It does not change the state.
    pub fn final(self: Adler32) u32 {
        return (self.b << 16) | self.a;
    }
};

/// Gives the checksum of `bytes` in one call.
pub fn hash(bytes: []const u8) u32 {
    var adler: Adler32 = .{};
    adler.update(bytes);
    return adler.final();
}

test "adler32: the known values" {
    try std.testing.expectEqual(@as(u32, 0x00000001), hash(""));
    try std.testing.expectEqual(@as(u32, 0x00620062), hash("a"));
    try std.testing.expectEqual(@as(u32, 0x024D0127), hash("abc"));
    try std.testing.expectEqual(@as(u32, 0x091E01DE), hash("123456789"));
    try std.testing.expectEqual(@as(u32, 0x02D70121), hash("IEND"));
    try std.testing.expectEqual(@as(u32, 0x5BDC0FDA), hash("The quick brown fox jumps over the lazy dog"));
}

test "adler32: a split at each index gives the same value" {
    const text = "The quick brown fox jumps over the lazy dog";
    for (0..text.len + 1) |i| {
        var adler: Adler32 = .{};
        adler.update(text[0..i]);
        adler.update(text[i..]);
        try std.testing.expectEqual(@as(u32, 0x5BDC0FDA), adler.final());
    }
}

test "adler32: one million bytes of 0xff" {
    const gpa = std.testing.allocator;
    const bytes = try gpa.alloc(u8, 1_000_000);
    defer gpa.free(bytes);
    @memset(bytes, 0xFF);
    try std.testing.expectEqual(@as(u32, 0x3843E1BE), hash(bytes));
}

test "adler32: 100,000 bytes with the value i % 256" {
    const gpa = std.testing.allocator;
    const bytes = try gpa.alloc(u8, 100_000);
    defer gpa.free(bytes);
    for (bytes, 0..) |*byte, i| byte.* = @truncate(i);
    try std.testing.expectEqual(@as(u32, 0x61657A0F), hash(bytes));
}

test "adler32: final does not change the state" {
    const text = "The quick brown fox jumps over the lazy dog";
    var adler: Adler32 = .{};
    adler.update(text[0..20]);
    try std.testing.expectEqual(adler.final(), adler.final());
    adler.update(text[20..]);
    try std.testing.expectEqual(hash(text), adler.final());
}
