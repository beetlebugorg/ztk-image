//! The image type: a width, a height, a pixel format, a row stride, and
//! the bytes of the pixels. The rows go from the top to the bottom, with
//! no padding between pixels. `init` checks the size against the limits of
//! the caller before it allocates.
// SPDX-License-Identifier: MIT

const std = @import("std");
const core = @import("core.zig");

pub const Image = struct {
    width: u32,
    height: u32,
    format: core.PixelFormat,
    /// The count of bytes from the start of one row to the start of the next.
    stride: usize,
    pixels: []u8,

    /// Makes an image with each byte zero. The caller calls `deinit` with
    /// the same allocator.
    pub fn init(gpa: std.mem.Allocator, width: u32, height: u32, format: core.PixelFormat, limits: core.Limits) core.Error!Image {
        const n = try limits.check(width, height, format);
        const pixels = gpa.alloc(u8, n) catch return error.OutOfMemory;
        @memset(pixels, 0);
        return .{ .width = width, .height = height, .format = format, .stride = @as(usize, width) * format.bytes(), .pixels = pixels };
    }

    pub fn deinit(self: *Image, gpa: std.mem.Allocator) void {
        gpa.free(self.pixels);
        self.* = undefined;
    }

    /// The bytes of row `y`. `y` must be less than the height.
    pub fn row(self: Image, y: u32) []u8 {
        std.debug.assert(y < self.height);
        const start = @as(usize, y) * self.stride;
        return self.pixels[start..][0 .. @as(usize, self.width) * self.format.bytes()];
    }
};

test "image: init checks the limits and gives rows" {
    const gpa = std.testing.allocator;
    var img = try Image.init(gpa, 3, 2, .rgb8, .{});
    defer img.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 9), img.stride);
    try std.testing.expectEqual(@as(usize, 18), img.pixels.len);
    img.row(1)[0] = 7;
    try std.testing.expectEqual(@as(u8, 7), img.pixels[9]);
    try std.testing.expectError(error.OverLimit, Image.init(gpa, 3, 2, .rgb8, .{ .max_pixels = 5 }));
}
