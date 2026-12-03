//! The root of the library. It names the public parts. Each part is one
//! file or folder of `src/`, and `docs/dev/design.md` has their layers.
// SPDX-License-Identifier: MIT

const std = @import("std");

pub const core = @import("core/core.zig");
pub const Image = @import("core/image.zig").Image;
pub const huffman = @import("codec/huffman.zig");
pub const pnm = @import("formats/pnm.zig");
pub const qoi = @import("formats/qoi.zig");
pub const tga = @import("formats/tga.zig");
pub const ico = @import("formats/ico.zig");
pub const geometry = @import("pipeline/geometry.zig");
pub const crc32 = @import("codec/crc32.zig");
pub const adler32 = @import("codec/adler32.zig");
pub const transform = @import("ops/transform.zig");
pub const adjust = @import("ops/adjust.zig");
pub const resize = @import("ops/resize.zig");
pub const bmp = @import("formats/bmp.zig");
pub const command = @import("pipeline/command.zig");
pub const exif = @import("meta/exif.zig");

test {
    std.testing.refAllDecls(@This());
}
