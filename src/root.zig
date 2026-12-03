//! The root of the library. It names the public parts. Each part is one
//! file or folder of `src/`, and `docs/dev/design.md` has their layers.
// SPDX-License-Identifier: MIT

const std = @import("std");

pub const core = @import("core/core.zig");
pub const Image = @import("core/image.zig").Image;
pub const pnm = @import("formats/pnm.zig");
pub const qoi = @import("formats/qoi.zig");
pub const geometry = @import("pipeline/geometry.zig");

test {
    std.testing.refAllDecls(@This());
}
