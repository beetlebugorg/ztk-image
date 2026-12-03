//! The core types: the pixel formats, the limits that a caller gives a
//! decoder, and the errors. A function checks a header against the limits
//! with `Limits.check` before it allocates.
// SPDX-License-Identifier: MIT

const std = @import("std");

/// The layout of one pixel. Alpha is straight, not premultiplied.
pub const PixelFormat = enum {
    gray8,
    gray_alpha8,
    rgb8,
    rgba8,

    /// The count of bytes of one pixel.
    pub fn bytes(self: PixelFormat) usize {
        return switch (self) {
            .gray8 => 1,
            .gray_alpha8 => 2,
            .rgb8 => 3,
            .rgba8 => 4,
        };
    }
};

/// The errors of a decoder or a parser.
pub const Error = error{
    /// The data is not of this format.
    NotThisFormat,
    /// The data ends before the image does.
    CutShort,
    /// A field has a value that the format does not permit.
    Corrupt,
    /// The format permits it, and this library does not read it.
    NotSupported,
    /// The image is larger than the limits of the caller.
    OverLimit,
    OutOfMemory,
};

/// The limits of the caller. The defaults are safe for hostile input.
pub const Limits = struct {
    max_width: u32 = 16384,
    max_height: u32 = 16384,
    max_pixels: u64 = 64 * 1024 * 1024,
    max_bytes: u64 = 256 * 1024 * 1024,

    /// Gives the count of bytes of the pixels, or an error when the size
    /// is zero or over a limit. It does not overflow.
    pub fn check(self: Limits, width: u32, height: u32, format: PixelFormat) Error!usize {
        if (width == 0 or height == 0) return error.Corrupt;
        if (width > self.max_width or height > self.max_height) return error.OverLimit;
        const pixels = @as(u64, width) * @as(u64, height);
        if (pixels > self.max_pixels) return error.OverLimit;
        const total = std.math.mul(u64, pixels, format.bytes()) catch return error.OverLimit;
        if (total > self.max_bytes) return error.OverLimit;
        return std.math.cast(usize, total) orelse error.OverLimit;
    }
};

test "core: the limits accept a small image and refuse a large one" {
    const l: Limits = .{};
    try std.testing.expectEqual(@as(usize, 12), try l.check(2, 2, .rgb8));
    try std.testing.expectError(error.Corrupt, l.check(0, 2, .rgb8));
    try std.testing.expectError(error.OverLimit, l.check(20000, 2, .rgb8));
    try std.testing.expectError(error.OverLimit, l.check(16384, 16384, .rgba8));
    const big: Limits = .{ .max_width = 0xffffffff, .max_height = 0xffffffff, .max_pixels = 0xffffffffffffffff, .max_bytes = 0xffffffffffffffff };
    try std.testing.expectError(error.OverLimit, big.check(0xffffffff, 0xffffffff, .rgba8));
}
