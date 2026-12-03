//! The CRC-32 of ISO 3309 and ITU-T V.42, as PNG uses it: the reflected
//! polynomial 0xEDB88320, the start value 0xFFFFFFFF, and a final XOR with
//! 0xFFFFFFFF. A table of 256 entries is made at comptime. An update goes
//! one byte at a time through the table.
// SPDX-License-Identifier: MIT

const std = @import("std");

/// The CRC-32 of ISO 3309 and ITU-T V.42, as PNG uses it.
pub const Crc32 = struct {
    /// The state. Start with `.{}`.
    state: u32 = 0xFFFFFFFF,

    /// Adds bytes to the checksum.
    pub fn update(self: *Crc32, bytes: []const u8) void {
        var state = self.state;
        for (bytes) |byte| {
            const index = @as(u8, @truncate(state)) ^ byte;
            state = table[index] ^ (state >> 8);
        }
        self.state = state;
    }

    /// Gives the checksum of all bytes so far. It does not change the state.
    pub fn final(self: Crc32) u32 {
        return self.state ^ 0xFFFFFFFF;
    }
};

/// Gives the checksum of `bytes` in one call.
pub fn hash(bytes: []const u8) u32 {
    var crc: Crc32 = .{};
    crc.update(bytes);
    return crc.final();
}

/// The table for the reflected polynomial 0xEDB88320.
const table: [256]u32 = makeTable();

fn makeTable() [256]u32 {
    @setEvalBranchQuota(10_000);
    var t: [256]u32 = undefined;
    for (&t, 0..) |*entry, i| {
        var c: u32 = i;
        for (0..8) |_| {
            c = if (c & 1 != 0) 0xEDB88320 ^ (c >> 1) else c >> 1;
        }
        entry.* = c;
    }
    return t;
}

test "crc32: the known values" {
    try std.testing.expectEqual(@as(u32, 0x00000000), hash(""));
    try std.testing.expectEqual(@as(u32, 0xE8B7BE43), hash("a"));
    try std.testing.expectEqual(@as(u32, 0x352441C2), hash("abc"));
    try std.testing.expectEqual(@as(u32, 0xCBF43926), hash("123456789"));
    try std.testing.expectEqual(@as(u32, 0xAE426082), hash("IEND"));
    try std.testing.expectEqual(@as(u32, 0x414FA339), hash("The quick brown fox jumps over the lazy dog"));
}

test "crc32: a split at each index gives the same value" {
    const text = "The quick brown fox jumps over the lazy dog";
    for (0..text.len + 1) |i| {
        var crc: Crc32 = .{};
        crc.update(text[0..i]);
        crc.update(text[i..]);
        try std.testing.expectEqual(@as(u32, 0x414FA339), crc.final());
    }
}

test "crc32: one million bytes of 0xff" {
    const gpa = std.testing.allocator;
    const bytes = try gpa.alloc(u8, 1_000_000);
    defer gpa.free(bytes);
    @memset(bytes, 0xFF);
    try std.testing.expectEqual(@as(u32, 0x13FBDA0D), hash(bytes));
}

test "crc32: final does not change the state" {
    const text = "The quick brown fox jumps over the lazy dog";
    var crc: Crc32 = .{};
    crc.update(text[0..20]);
    try std.testing.expectEqual(crc.final(), crc.final());
    crc.update(text[20..]);
    try std.testing.expectEqual(hash(text), crc.final());
}
