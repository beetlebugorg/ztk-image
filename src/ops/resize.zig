//! The separable resample of `gray8`, `rgb8`, and `rgba8`. One axis has a
//! window of source taps for each result position. The window and the
//! filter weights use integer positions, so a result position and its
//! mirror get the same weights in reverse order. The weights are fixed
//! point with 14 bits, stored as `i16`, and sum to 16,384. The horizontal
//! pass makes a middle row with 7 bits after the point. The vertical pass
//! uses `i64` and a ring of middle rows, so memory holds only the rows
//! that the filter touches.
// SPDX-License-Identifier: MIT

const std = @import("std");
const core = @import("../core/core.zig");
const Image = @import("../core/image.zig").Image;

/// The filter that reconstructs the samples of one axis.
pub const Filter = enum { box, triangle, catmull_rom, lanczos3 };

const fixed_one: i32 = 16384;
const middle_round: i32 = 64;
const result_round: i64 = 1 << 20;

const Axis = struct {
    lo: []u32,
    weights: []i16,
    stride: u32,
};

const Window = struct {
    lo: u32,
    count: u32,
};

fn radius2(filter: Filter) i64 {
    return switch (filter) {
        .box => 1,
        .triangle => 2,
        .catmull_rom => 4,
        .lanczos3 => 6,
    };
}

fn sinc(t: f64) f64 {
    if (t == 0) return 1;
    const p = std.math.pi * t;
    return std.math.sin(p) / p;
}

fn filterWeight(filter: Filter, a: f64) f64 {
    std.debug.assert(a >= 0);
    return switch (filter) {
        .box => if (a < 0.5) 1 else if (a == 0.5) 0.5 else 0,
        .triangle => if (a < 1) 1 - a else 0,
        .catmull_rom => {
            if (a < 1) return 1.5 * a * a * a - 2.5 * a * a + 1;
            if (a < 2) return -0.5 * a * a * a + 2.5 * a * a - 4 * a + 2;
            return 0;
        },
        .lanczos3 => if (a < 3) sinc(a) * sinc(a / 3) else 0,
    };
}

fn absI64(v: i64) i64 {
    return if (v < 0) -v else v;
}

fn ceilDiv(a: i64, b: i64) i64 {
    return -@divFloor(-a, b);
}

/// The taps of result position `i` on one axis. `n` is the source length
/// and `m` is the result length.
fn window(n: u32, m: u32, filter: Filter, i: u32) Window {
    const nn: i64 = n;
    const mm: i64 = m;
    const big_m: i64 = @max(nn, mm);
    const r2 = radius2(filter);
    const c = (2 * @as(i64, i) + 1) * nn;
    const den = 2 * mm;
    const lo_i = @max(0, ceilDiv(c - r2 * big_m - mm, den));
    const hi_i = @min(nn - 1, @divFloor(c + r2 * big_m - mm, den));
    if (hi_i < lo_i) return .{ .lo = 0, .count = 0 };
    return .{ .lo = @intCast(lo_i), .count = @intCast(hi_i - lo_i + 1) };
}

fn axisStride(n: u32, m: u32, filter: Filter) u32 {
    var stride: u32 = 1;
    for (0..m) |i| {
        stride = @max(stride, window(n, m, filter, @intCast(i)).count);
    }
    return stride;
}

fn addWeight(weights: []i16, index: usize, delta: i32) void {
    const v = @as(i32, weights[index]) + delta;
    std.debug.assert(v >= std.math.minInt(i16) and v <= std.math.maxInt(i16));
    weights[index] = @intCast(v);
}

/// Makes the `lo` table and the fixed weights of one axis.
fn makeAxis(gpa: std.mem.Allocator, n: u32, m: u32, filter: Filter) !Axis {
    const stride = axisStride(n, m, filter);
    const lo_table = try gpa.alloc(u32, m);
    errdefer gpa.free(lo_table);
    const weights = try gpa.alloc(i16, @as(usize, m) * stride);
    errdefer gpa.free(weights);
    @memset(weights, 0);

    const nn: i64 = n;
    const mm: i64 = m;
    const big_m: i64 = @max(nn, mm);
    const scale = @as(f64, @floatFromInt(2 * big_m));
    for (0..m) |i| {
        const win = window(n, m, filter, @intCast(i));
        lo_table[i] = win.lo;
        if (win.count == 0) continue;
        const c = (2 * @as(i64, @intCast(i)) + 1) * nn;
        const base = @as(usize, i) * stride;

        var t: f64 = 0;
        for (0..win.count) |k| {
            const j = @as(i64, win.lo) + @as(i64, @intCast(k));
            const d = (2 * j + 1) * mm - c;
            const a = @as(f64, @floatFromInt(absI64(d))) / scale;
            t += filterWeight(filter, a);
        }
        std.debug.assert(t > 0);

        var sum: i32 = 0;
        var min_abs: i64 = std.math.maxInt(i64);
        for (0..win.count) |k| {
            const j = @as(i64, win.lo) + @as(i64, @intCast(k));
            const d = (2 * j + 1) * mm - c;
            const a = @as(f64, @floatFromInt(absI64(d))) / scale;
            const fixed: i32 = @intFromFloat(@round(filterWeight(filter, a) / t * 16384));
            std.debug.assert(fixed >= std.math.minInt(i16) and fixed <= std.math.maxInt(i16));
            weights[base + k] = @intCast(fixed);
            sum += fixed;
            min_abs = @min(min_abs, absI64(d));
        }

        const rem = fixed_one - sum;
        var first: ?usize = null;
        var second: ?usize = null;
        for (0..win.count) |k| {
            const j = @as(i64, win.lo) + @as(i64, @intCast(k));
            const d = (2 * j + 1) * mm - c;
            if (absI64(d) == min_abs) {
                if (first == null) first = k else if (second == null) second = k;
            }
        }
        if (second == null) {
            addWeight(weights, base + first.?, rem);
        } else {
            const k1 = first.?;
            const k2 = second.?;
            const j1 = @as(i64, win.lo) + @as(i64, @intCast(k1));
            const j2 = @as(i64, win.lo) + @as(i64, @intCast(k2));
            const d1 = (2 * j1 + 1) * mm - c;
            const d2 = (2 * j2 + 1) * mm - c;
            const neg = if (d1 < 0) k1 else k2;
            const pos = if (d2 > 0) k2 else k1;
            const center = 2 * @as(i64, @intCast(i)) + 1;
            if (center < mm) {
                addWeight(weights, base + neg, rem);
            } else if (center > mm) {
                addWeight(weights, base + pos, rem);
            } else {
                std.debug.assert(@rem(rem, 2) == 0);
                addWeight(weights, base + neg, @divTrunc(rem, 2));
                addWeight(weights, base + pos, @divTrunc(rem, 2));
            }
        }

        var check: i32 = 0;
        for (0..win.count) |k| check += weights[base + k];
        std.debug.assert(check == fixed_one);
    }
    return .{ .lo = lo_table, .weights = weights, .stride = stride };
}

/// The count of taps that `run` reads at `lo`: the stride of the axis, or
/// less at the end of the source. The taps past the window have weight 0.
/// `lo` grows with the position and the ring has `stride` rows, so a row
/// that `run` makes early never takes the slot of a row that it needs.
fn taps(axis: Axis, n: u32, lo: u32) u32 {
    return @min(axis.stride, n - lo);
}

fn freeAxis(gpa: std.mem.Allocator, axis: *Axis) void {
    gpa.free(axis.lo);
    gpa.free(axis.weights);
    axis.* = undefined;
}

fn addBytes(total: *u64, factors: []const u64) core.Error!void {
    var v: u64 = 1;
    for (factors) |f| v = std.math.mul(u64, v, f) catch return error.OverLimit;
    total.* = std.math.add(u64, total.*, v) catch return error.OverLimit;
}

/// A plan for one source size, one result size, one pixel format, and one
/// filter. `init` makes all tables and buffers. `run` makes no allocation.
pub const Resizer = struct {
    src_width: u32,
    src_height: u32,
    dst_width: u32,
    dst_height: u32,
    format: core.PixelFormat,
    filter: Filter,
    horizontal: Axis,
    vertical: Axis,
    ring: []i32,
    premul: []u8,

    /// Makes the tables and buffers of one plan.
    pub fn init(
        gpa: std.mem.Allocator,
        src_width: u32,
        src_height: u32,
        dst_width: u32,
        dst_height: u32,
        format: core.PixelFormat,
        filter: Filter,
        limits: core.Limits,
    ) core.Error!Resizer {
        if (format == .gray_alpha8) return error.NotSupported;
        if (src_width == 0 or src_height == 0) {
            _ = try limits.check(src_width, src_height, format);
            return error.Corrupt;
        }
        _ = try limits.check(dst_width, dst_height, format);

        const stride_h = axisStride(src_width, dst_width, filter);
        const stride_v = axisStride(src_height, dst_height, filter);
        const channels = format.bytes();
        var total: u64 = 0;
        try addBytes(&total, &.{ dst_width, stride_h, 2 });
        try addBytes(&total, &.{ dst_width, 4 });
        try addBytes(&total, &.{ dst_height, stride_v, 2 });
        try addBytes(&total, &.{ dst_height, 4 });
        try addBytes(&total, &.{ stride_v, dst_width, channels, 4 });
        if (format == .rgba8) try addBytes(&total, &.{ src_width, 4 });
        if (total > limits.max_bytes or total > std.math.maxInt(usize)) {
            return error.OverLimit;
        }

        var horizontal = try makeAxis(gpa, src_width, dst_width, filter);
        errdefer freeAxis(gpa, &horizontal);
        var vertical = try makeAxis(gpa, src_height, dst_height, filter);
        errdefer freeAxis(gpa, &vertical);

        const ring_len = @as(usize, stride_v) * dst_width * channels;
        const ring = gpa.alloc(i32, ring_len) catch return error.OutOfMemory;
        errdefer gpa.free(ring);
        const premul: []u8 = if (format == .rgba8)
            gpa.alloc(u8, @as(usize, src_width) * 4) catch return error.OutOfMemory
        else
            &.{};
        errdefer if (format == .rgba8) gpa.free(premul);

        return .{
            .src_width = src_width,
            .src_height = src_height,
            .dst_width = dst_width,
            .dst_height = dst_height,
            .format = format,
            .filter = filter,
            .horizontal = horizontal,
            .vertical = vertical,
            .ring = ring,
            .premul = premul,
        };
    }

    /// Frees the tables and buffers of the plan.
    pub fn deinit(self: *Resizer, gpa: std.mem.Allocator) void {
        gpa.free(self.horizontal.lo);
        gpa.free(self.horizontal.weights);
        gpa.free(self.vertical.lo);
        gpa.free(self.vertical.weights);
        gpa.free(self.ring);
        if (self.format == .rgba8) gpa.free(self.premul);
        self.* = undefined;
    }

    /// The count of bytes that `init` allocated.
    pub fn memory(self: Resizer) usize {
        var total: usize = 0;
        total += self.horizontal.weights.len * @sizeOf(i16);
        total += self.horizontal.lo.len * @sizeOf(u32);
        total += self.vertical.weights.len * @sizeOf(i16);
        total += self.vertical.lo.len * @sizeOf(u32);
        total += self.ring.len * @sizeOf(i32);
        if (self.format == .rgba8) total += self.premul.len;
        return total;
    }

    fn horizontalPass(self: *Resizer, src: Image, y: u32) void {
        const channels = self.format.bytes();
        const row_bytes = @as(usize, self.dst_width) * channels;
        const src_row = src.row(y);
        if (self.format == .rgba8) {
            for (0..self.src_width) |x| {
                const p = src_row[x * 4 ..][0..4];
                const a = p[3];
                self.premul[x * 4 + 0] = @intCast((@as(u32, p[0]) * a + 127) / 255);
                self.premul[x * 4 + 1] = @intCast((@as(u32, p[1]) * a + 127) / 255);
                self.premul[x * 4 + 2] = @intCast((@as(u32, p[2]) * a + 127) / 255);
                self.premul[x * 4 + 3] = a;
            }
        }

        const slot = (@as(usize, y) % self.vertical.stride) * row_bytes;
        const middle = self.ring[slot..][0..row_bytes];
        for (0..self.dst_width) |x| {
            const lo = self.horizontal.lo[x];
            const count = taps(self.horizontal, self.src_width, lo);
            const weights = self.horizontal.weights[x * self.horizontal.stride ..][0..count];
            for (0..channels) |ch| {
                var acc: i32 = 0;
                for (0..count) |k| {
                    const sample = if (self.format == .rgba8)
                        self.premul[(lo + k) * channels + ch]
                    else
                        src_row[(lo + k) * channels + ch];
                    acc += @as(i32, weights[k]) * @as(i32, sample);
                }
                middle[x * channels + ch] = (acc + middle_round) >> 7;
            }
        }
    }

    fn verticalValue(
        self: *Resizer,
        weights: []const i16,
        lo: u32,
        x: usize,
        ch: usize,
        row_stride: usize,
        channels: usize,
    ) i64 {
        var acc: i64 = 0;
        for (0..weights.len) |k| {
            const y = @as(usize, lo + @as(u32, @intCast(k)));
            const slot = (y % self.vertical.stride) * row_stride + x * channels + ch;
            acc += @as(i64, weights[k]) * @as(i64, self.ring[slot]);
        }
        return (acc + result_round) >> 21;
    }

    fn verticalPass(self: *Resizer, dst: *Image, i: u32, lo: u32, count: u32) void {
        const channels = self.format.bytes();
        const row_stride = @as(usize, self.dst_width) * channels;
        const weights = self.vertical.weights[@as(usize, i) * self.vertical.stride ..][0..count];
        const dst_row = dst.row(i);
        if (self.format == .rgba8) {
            for (0..self.dst_width) |x| {
                var p: [4]u8 = undefined;
                for (0..4) |ch| {
                    const v = self.verticalValue(weights, lo, x, ch, row_stride, channels);
                    p[ch] = @intCast(@max(0, @min(255, v)));
                }
                const a = p[3];
                const out = dst_row[x * 4 ..][0..4];
                if (a == 0) {
                    out.* = .{ 0, 0, 0, 0 };
                } else {
                    out[3] = a;
                    for (0..3) |ch| {
                        const c = (@as(u32, p[ch]) * 255 + a / 2) / a;
                        out[ch] = @intCast(@min(255, c));
                    }
                }
            }
        } else {
            for (0..self.dst_width) |x| {
                for (0..channels) |ch| {
                    const v = self.verticalValue(weights, lo, x, ch, row_stride, channels);
                    dst_row[x * channels + ch] = @intCast(@max(0, @min(255, v)));
                }
            }
        }
    }

    /// Resizes `src` into `dst`. Both must have the sizes and the format
    /// of the plan.
    pub fn run(self: *Resizer, src: Image, dst: *Image) error{SizeMismatch}!void {
        if (src.width != self.src_width or src.height != self.src_height or
            src.format != self.format) return error.SizeMismatch;
        if (dst.width != self.dst_width or dst.height != self.dst_height or
            dst.format != self.format) return error.SizeMismatch;

        var next_row: u32 = 0;
        for (0..self.dst_height) |i| {
            const lo = self.vertical.lo[i];
            const count = taps(self.vertical, self.src_height, lo);
            const hi = lo + count;
            while (next_row < hi) : (next_row += 1) {
                self.horizontalPass(src, next_row);
            }
            self.verticalPass(dst, @intCast(i), lo, count);
        }
    }
};

/// Makes a plan, makes the result image, runs the plan, and frees the plan.
pub fn resize(
    gpa: std.mem.Allocator,
    src: Image,
    dst_width: u32,
    dst_height: u32,
    filter: Filter,
    limits: core.Limits,
) core.Error!Image {
    var resizer = try Resizer.init(
        gpa,
        src.width,
        src.height,
        dst_width,
        dst_height,
        src.format,
        filter,
        limits,
    );
    defer resizer.deinit(gpa);
    var dst = try Image.init(gpa, dst_width, dst_height, src.format, limits);
    errdefer dst.deinit(gpa);
    resizer.run(src, &dst) catch unreachable;
    return dst;
}

fn makeImage(
    gpa: std.mem.Allocator,
    width: u32,
    height: u32,
    format: core.PixelFormat,
    data: []const u8,
) !Image {
    var image = try Image.init(gpa, width, height, format, .{});
    errdefer image.deinit(gpa);
    const row_bytes = @as(usize, width) * format.bytes();
    for (0..height) |y| {
        @memcpy(image.row(@intCast(y)), data[y * row_bytes ..][0..row_bytes]);
    }
    return image;
}

fn expectGrayRow(
    gpa: std.mem.Allocator,
    data: []const u8,
    dst_width: u32,
    filter: Filter,
    expected: []const u8,
) !void {
    var src = try makeImage(gpa, @intCast(data.len), 1, .gray8, data);
    defer src.deinit(gpa);
    var dst = try resize(gpa, src, dst_width, 1, filter, .{});
    defer dst.deinit(gpa);
    try std.testing.expectEqualSlices(u8, expected, dst.pixels);
}

fn expectAxisRow(axis: Axis, index: usize, lo: u32, expected: []const i16) !void {
    try std.testing.expectEqual(lo, axis.lo[index]);
    const row = axis.weights[index * axis.stride ..][0..axis.stride];
    try std.testing.expectEqualSlices(i16, expected, row[0..expected.len]);
    for (row[expected.len..]) |v| try std.testing.expectEqual(@as(i16, 0), v);
}

test "resize: identity for each filter and format" {
    const gpa = std.testing.allocator;
    const filters = [_]Filter{ .box, .triangle, .catmull_rom, .lanczos3 };
    const formats = [_]core.PixelFormat{ .gray8, .rgb8, .rgba8 };
    for (filters) |filter| for (formats) |format| {
        const channels = format.bytes();
        var data: [7 * 5 * 4]u8 = undefined;
        for (0..7 * 5) |p| {
            for (0..channels) |ch| {
                data[p * channels + ch] = @intCast((p * 37 + ch * 53) % 251);
            }
            if (format == .rgba8) data[p * 4 + 3] = 255;
        }
        var src = try makeImage(gpa, 7, 5, format, data[0 .. 7 * 5 * channels]);
        defer src.deinit(gpa);
        var dst = try resize(gpa, src, 7, 5, filter, .{});
        defer dst.deinit(gpa);
        try std.testing.expectEqualSlices(u8, src.pixels, dst.pixels);
    };
}

test "resize: a constant image stays constant" {
    const gpa = std.testing.allocator;
    const filters = [_]Filter{ .box, .triangle, .catmull_rom, .lanczos3 };
    const formats = [_]core.PixelFormat{ .gray8, .rgb8, .rgba8 };
    const sizes = [_][2]u32{ .{ 5, 4 }, .{ 13, 9 }, .{ 31, 20 } };
    for (filters) |filter| for (formats) |format| for (sizes) |size| {
        const channels = format.bytes();
        var data: [13 * 9 * 4]u8 = undefined;
        for (0..13 * 9) |p| {
            for (0..channels) |ch| data[p * channels + ch] = 77;
            if (format == .rgba8) data[p * 4 + 3] = 255;
        }
        var src = try makeImage(gpa, 13, 9, format, data[0 .. 13 * 9 * channels]);
        defer src.deinit(gpa);
        var dst = try resize(gpa, src, size[0], size[1], filter, .{});
        defer dst.deinit(gpa);
        for (0..@as(usize, size[0]) * size[1]) |p| {
            for (0..channels) |ch| {
                const expected: u8 = if (format == .rgba8 and ch == 3) 255 else 77;
                try std.testing.expectEqual(expected, dst.pixels[p * channels + ch]);
            }
        }
    };
}

test "resize: known values" {
    const gpa = std.testing.allocator;
    try expectGrayRow(gpa, &.{ 10, 20, 30, 41 }, 2, .box, &.{ 15, 36 });
    try expectGrayRow(gpa, &.{ 0, 255 }, 4, .triangle, &.{ 0, 64, 191, 255 });
    try expectGrayRow(gpa, &.{ 0, 0, 0, 255, 255, 255 }, 4, .catmull_rom, &.{ 0, 12, 243, 255 });
    try expectGrayRow(gpa, &.{ 0, 0, 255, 255 }, 8, .catmull_rom, &.{ 0, 0, 0, 52, 203, 255, 255, 255 });
}

test "resize: the fixed weights of one axis" {
    const gpa = std.testing.allocator;
    var triangle = try makeAxis(gpa, 4, 2, .triangle);
    defer freeAxis(gpa, &triangle);
    try expectAxisRow(triangle, 0, 0, &.{ 7021, 7022, 2341 });
    try expectAxisRow(triangle, 1, 1, &.{ 2341, 7022, 7021 });

    var box = try makeAxis(gpa, 11, 4, .box);
    defer freeAxis(gpa, &box);
    try expectAxisRow(box, 0, 0, &.{ 5461, 5462, 5461 });
    try expectAxisRow(box, 1, 3, &.{ 6554, 6553, 3277 });
    try expectAxisRow(box, 2, 5, &.{ 3277, 6553, 6554 });
    try expectAxisRow(box, 3, 8, &.{ 5461, 5462, 5461 });

    var cubic = try makeAxis(gpa, 6, 4, .catmull_rom);
    defer freeAxis(gpa, &cubic);
    try expectAxisRow(cubic, 0, 0, &.{ 10738, 6442, -663, -133 });
    try expectAxisRow(cubic, 1, 0, &.{ -627, 6097, 10161, 1430, -677 });
    try expectAxisRow(cubic, 2, 1, &.{ -677, 1430, 10161, 6097, -627 });
    try expectAxisRow(cubic, 3, 2, &.{ -133, -663, 6442, 10738 });
}

test "resize: each weight set sums to 16384" {
    const gpa = std.testing.allocator;
    const filters = [_]Filter{ .box, .triangle, .catmull_rom, .lanczos3 };
    const sizes = [_][4]u32{
        .{ 17, 13, 5, 4 }, .{ 17, 13, 40, 31 },  .{ 64, 48, 16, 12 },
        .{ 9, 5, 3, 2 },   .{ 1, 1, 5, 3 },      .{ 5, 3, 1, 1 },
        .{ 33, 1, 8, 1 },  .{ 100, 80, 25, 20 }, .{ 13, 17, 51, 9 },
    };
    for (filters) |filter| for (sizes) |s| {
        var h = try makeAxis(gpa, s[0], s[2], filter);
        defer freeAxis(gpa, &h);
        var v = try makeAxis(gpa, s[1], s[3], filter);
        defer freeAxis(gpa, &v);
        for (0..s[2]) |i| {
            const win = window(s[0], s[2], filter, @intCast(i));
            var sum: i32 = 0;
            for (h.weights[i * h.stride ..][0..win.count]) |w| sum += w;
            try std.testing.expectEqual(fixed_one, sum);
        }
        for (0..s[3]) |i| {
            const win = window(s[1], s[3], filter, @intCast(i));
            var sum: i32 = 0;
            for (v.weights[i * v.stride ..][0..win.count]) |w| sum += w;
            try std.testing.expectEqual(fixed_one, sum);
        }
    };
}

test "resize: premultiplied alpha" {
    const gpa = std.testing.allocator;
    const data = [_]u8{ 255, 0, 0, 255, 0, 0, 255, 0 };
    var src = try makeImage(gpa, 2, 1, .rgba8, &data);
    defer src.deinit(gpa);
    var dst = try resize(gpa, src, 1, 1, .box, .{});
    defer dst.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 128 }, dst.pixels);
}

const FloatAxis = struct {
    lo: []u32,
    count: []u32,
    weights: []f64,
    stride: u32,
};

fn freeFloatAxis(gpa: std.mem.Allocator, axis: *FloatAxis) void {
    gpa.free(axis.lo);
    gpa.free(axis.count);
    gpa.free(axis.weights);
    axis.* = undefined;
}

fn makeFloatAxis(gpa: std.mem.Allocator, n: u32, m: u32, filter: Filter) !FloatAxis {
    const stride = axisStride(n, m, filter);
    const lo = try gpa.alloc(u32, m);
    errdefer gpa.free(lo);
    const count = try gpa.alloc(u32, m);
    errdefer gpa.free(count);
    const weights = try gpa.alloc(f64, @as(usize, m) * stride);
    errdefer gpa.free(weights);
    @memset(weights, 0);

    const nn: i64 = n;
    const mm: i64 = m;
    const big_m: i64 = @max(nn, mm);
    const scale = @as(f64, @floatFromInt(2 * big_m));
    for (0..m) |i| {
        const win = window(n, m, filter, @intCast(i));
        lo[i] = win.lo;
        count[i] = win.count;
        const c = (2 * @as(i64, @intCast(i)) + 1) * nn;
        var t: f64 = 0;
        for (0..win.count) |k| {
            const j = @as(i64, win.lo) + @as(i64, @intCast(k));
            const d = (2 * j + 1) * mm - c;
            const a = @as(f64, @floatFromInt(absI64(d))) / scale;
            t += filterWeight(filter, a);
        }
        for (0..win.count) |k| {
            const j = @as(i64, win.lo) + @as(i64, @intCast(k));
            const d = (2 * j + 1) * mm - c;
            const a = @as(f64, @floatFromInt(absI64(d))) / scale;
            weights[i * stride + k] = filterWeight(filter, a) / t;
        }
    }
    return .{ .lo = lo, .count = count, .weights = weights, .stride = stride };
}

fn referenceResize(
    gpa: std.mem.Allocator,
    src: Image,
    dst_width: u32,
    dst_height: u32,
    filter: Filter,
) !Image {
    const channels = src.format.bytes();
    var fh = try makeFloatAxis(gpa, src.width, dst_width, filter);
    defer freeFloatAxis(gpa, &fh);
    var fv = try makeFloatAxis(gpa, src.height, dst_height, filter);
    defer freeFloatAxis(gpa, &fv);

    const middle = try gpa.alloc(f64, @as(usize, src.height) * dst_width * channels);
    defer gpa.free(middle);
    for (0..src.height) |y| {
        const src_row = src.row(@intCast(y));
        for (0..dst_width) |x| {
            const count = fh.count[x];
            const lo = fh.lo[x];
            const weights = fh.weights[x * fh.stride ..][0..count];
            for (0..channels) |ch| {
                var acc: f64 = 0;
                for (0..count) |k| {
                    const sample = src_row[(lo + k) * channels + ch];
                    acc += weights[k] * @as(f64, @floatFromInt(sample));
                }
                middle[(y * dst_width + x) * channels + ch] = acc;
            }
        }
    }

    var dst = try Image.init(gpa, dst_width, dst_height, src.format, .{});
    errdefer dst.deinit(gpa);
    for (0..dst_height) |i| {
        const count = fv.count[i];
        const lo = fv.lo[i];
        const weights = fv.weights[i * fv.stride ..][0..count];
        const dst_row = dst.row(@intCast(i));
        for (0..dst_width) |x| {
            for (0..channels) |ch| {
                var acc: f64 = 0;
                for (0..count) |k| {
                    acc += weights[k] * middle[((lo + k) * dst_width + x) * channels + ch];
                }
                const rounded = @max(0, @min(255, @floor(acc + 0.5)));
                dst_row[x * channels + ch] = @intFromFloat(rounded);
            }
        }
    }
    return dst;
}

test "resize: the fixed point is within one level of the float reference" {
    const gpa = std.testing.allocator;
    const filters = [_]Filter{ .box, .triangle, .catmull_rom, .lanczos3 };
    const sizes = [_][4]u32{
        .{ 17, 13, 5, 4 },    .{ 17, 13, 40, 31 }, .{ 64, 48, 16, 12 },
        .{ 9, 5, 3, 2 },      .{ 5, 3, 1, 1 },     .{ 33, 1, 8, 1 },
        .{ 100, 80, 25, 20 }, .{ 13, 17, 51, 9 },
    };
    var prng = std.Random.DefaultPrng.init(0x12345678);
    const random = prng.random();
    for (filters) |filter| for (sizes) |s| {
        for ([_]core.PixelFormat{ .gray8, .rgb8 }) |format| {
            const channels = format.bytes();
            const data = try gpa.alloc(u8, @as(usize, s[0]) * s[1] * channels);
            defer gpa.free(data);
            random.bytes(data);
            var src = try makeImage(gpa, s[0], s[1], format, data);
            defer src.deinit(gpa);
            var dst = try resize(gpa, src, s[2], s[3], filter, .{});
            defer dst.deinit(gpa);
            var reference = try referenceResize(gpa, src, s[2], s[3], filter);
            defer reference.deinit(gpa);
            for (dst.pixels, reference.pixels) |a, b| {
                const diff = if (a > b) a - b else b - a;
                try std.testing.expect(diff <= 1);
            }
        }
    };
}

test "resize: mirrored positions have mirrored weights" {
    const gpa = std.testing.allocator;
    const filters = [_]Filter{ .box, .triangle, .catmull_rom, .lanczos3 };
    for (filters) |filter| {
        for (1..41) |n| for (1..41) |m| {
            var axis = try makeAxis(gpa, @intCast(n), @intCast(m), filter);
            defer freeAxis(gpa, &axis);
            for (0..m) |i| {
                const win = window(@intCast(n), @intCast(m), filter, @intCast(i));
                const mirror = window(@intCast(n), @intCast(m), filter, @intCast(m - 1 - i));
                try std.testing.expectEqual(win.count, mirror.count);
                try std.testing.expectEqual(win.lo, axis.lo[i]);
                try std.testing.expectEqual(
                    @as(u32, @intCast(n)) - win.lo - win.count,
                    axis.lo[m - 1 - i],
                );
                for (0..win.count) |k| {
                    try std.testing.expectEqual(
                        axis.weights[i * axis.stride + k],
                        axis.weights[(m - 1 - i) * axis.stride + win.count - 1 - k],
                    );
                }
            }
        };
    }
}

test "resize: a mirrored source gives a mirrored result" {
    const gpa = std.testing.allocator;
    const filters = [_]Filter{ .box, .triangle, .catmull_rom, .lanczos3 };
    const data = [_]u8{ 0, 255, 40, 200, 80, 120, 80, 200, 40, 255, 0 };
    for (filters) |filter| {
        for ([_]u32{ 4, 23 }) |dst_width| {
            var src = try makeImage(gpa, 11, 1, .gray8, &data);
            defer src.deinit(gpa);
            var dst = try resize(gpa, src, dst_width, 1, filter, .{});
            defer dst.deinit(gpa);
            for (0..dst_width) |x| {
                try std.testing.expectEqual(dst.pixels[x], dst.pixels[dst_width - 1 - x]);
            }
        }
    }
    try expectGrayRow(
        gpa,
        &.{ 0, 10, 20, 30, 40, 50, 60, 70, 80, 90, 100 },
        4,
        .box,
        &.{ 10, 38, 62, 90 },
    );
}

test "resize: edge sizes" {
    const gpa = std.testing.allocator;
    const filters = [_]Filter{ .box, .triangle, .catmull_rom, .lanczos3 };
    for (filters) |filter| {
        var one = try makeImage(gpa, 1, 1, .gray8, &.{200});
        defer one.deinit(gpa);
        var grown = try resize(gpa, one, 7, 5, filter, .{});
        defer grown.deinit(gpa);
        for (grown.pixels) |v| try std.testing.expectEqual(@as(u8, 200), v);

        var row = try makeImage(gpa, 7, 1, .gray8, &.{ 0, 20, 40, 60, 80, 100, 120 });
        defer row.deinit(gpa);
        var row_small = try resize(gpa, row, 1, 1, filter, .{});
        defer row_small.deinit(gpa);
        var row_ref = try referenceResize(gpa, row, 1, 1, filter);
        defer row_ref.deinit(gpa);
        for (row_small.pixels, row_ref.pixels) |a, b| {
            const diff = if (a > b) a - b else b - a;
            try std.testing.expect(diff <= 1);
        }

        var col = try makeImage(gpa, 1, 7, .gray8, &.{ 0, 20, 40, 60, 80, 100, 120 });
        defer col.deinit(gpa);
        var col_small = try resize(gpa, col, 1, 1, filter, .{});
        defer col_small.deinit(gpa);
        var col_ref = try referenceResize(gpa, col, 1, 1, filter);
        defer col_ref.deinit(gpa);
        for (col_small.pixels, col_ref.pixels) |a, b| {
            const diff = if (a > b) a - b else b - a;
            try std.testing.expect(diff <= 1);
        }

        var same = try resize(gpa, one, 1, 1, filter, .{});
        defer same.deinit(gpa);
        try std.testing.expectEqualSlices(u8, one.pixels, same.pixels);
    }
}

test "resize: the ring holds only the rows of the filter" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xabcdef);
    const random = prng.random();

    const down_data = try gpa.alloc(u8, 40 * 300);
    defer gpa.free(down_data);
    random.bytes(down_data);
    var down_src = try makeImage(gpa, 40, 300, .gray8, down_data);
    defer down_src.deinit(gpa);
    var down = try Resizer.init(gpa, 40, 300, 40, 7, .gray8, .lanczos3, .{});
    defer down.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 258), down.vertical.stride);
    try std.testing.expectEqual(@as(u32, 7), down.horizontal.stride);
    try std.testing.expectEqual(@as(usize, 45640), down.memory());
    try std.testing.expect(down.memory() < 40 * 300 * 4);
    var down_dst = try Image.init(gpa, 40, 7, .gray8, .{});
    defer down_dst.deinit(gpa);
    try down.run(down_src, &down_dst);
    var down_ref = try referenceResize(gpa, down_src, 40, 7, .lanczos3);
    defer down_ref.deinit(gpa);
    for (down_dst.pixels, down_ref.pixels) |a, b| {
        const diff = if (a > b) a - b else b - a;
        try std.testing.expect(diff <= 1);
    }

    const up_data = try gpa.alloc(u8, 40 * 7);
    defer gpa.free(up_data);
    random.bytes(up_data);
    var up_src = try makeImage(gpa, 40, 7, .gray8, up_data);
    defer up_src.deinit(gpa);
    var up = try Resizer.init(gpa, 40, 7, 40, 300, .gray8, .lanczos3, .{});
    defer up.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 6480), up.memory());
    try std.testing.expect(up.memory() < 40 * 300 * 4);
    var up_dst = try Image.init(gpa, 40, 300, .gray8, .{});
    defer up_dst.deinit(gpa);
    try up.run(up_src, &up_dst);
    var up_ref = try referenceResize(gpa, up_src, 40, 300, .lanczos3);
    defer up_ref.deinit(gpa);
    for (up_dst.pixels, up_ref.pixels) |a, b| {
        const diff = if (a > b) a - b else b - a;
        try std.testing.expect(diff <= 1);
    }
}

test "resize: errors" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(
        error.NotSupported,
        Resizer.init(gpa, 4, 4, 2, 2, .gray_alpha8, .box, .{}),
    );
    try std.testing.expectError(
        error.Corrupt,
        Resizer.init(gpa, 4, 4, 0, 5, .gray8, .box, .{}),
    );
    try std.testing.expectError(
        error.Corrupt,
        Resizer.init(gpa, 0, 4, 2, 2, .gray8, .box, .{}),
    );
    try std.testing.expectError(
        error.OverLimit,
        Resizer.init(gpa, 4, 4, 4, 2, .gray8, .box, .{ .max_width = 3 }),
    );
    try std.testing.expectError(
        error.OverLimit,
        Resizer.init(gpa, 1000, 1000, 999, 999, .gray8, .box, .{ .max_bytes = 100 }),
    );

    var src = try Image.init(gpa, 4, 4, .gray8, .{});
    defer src.deinit(gpa);
    var dst = try Image.init(gpa, 3, 2, .gray8, .{});
    defer dst.deinit(gpa);
    var resizer = try Resizer.init(gpa, 4, 4, 2, 2, .gray8, .box, .{});
    defer resizer.deinit(gpa);
    try std.testing.expectError(error.SizeMismatch, resizer.run(src, &dst));
}

test "resize: the convenience function frees its plan" {
    const gpa = std.testing.allocator;
    var src = try Image.init(gpa, 5, 3, .rgb8, .{});
    defer src.deinit(gpa);
    for (src.pixels, 0..) |*v, i| v.* = @intCast(i % 251);
    var dst = try resize(gpa, src, 2, 2, .lanczos3, .{});
    dst.deinit(gpa);
}
