//! The parser of a geometry: the text form of a size and a place that an
//! image service uses.
//!
//! The grammar is:
//!
//! ```
//! geometry = width "x" height [flags] [offset]
//!          | width [flags]
//!          | "x" height [flags]
//!          | percent [flags]
//!          | offset
//! width    = number
//! height   = number
//! percent  = number "%" ["x" number "%"]
//! flags    = flag {flag}
//! flag     = "!" | ">" | "<" | "^"
//! offset   = signed signed
//! signed   = ("+" | "-") number
//! number   = digit {digit}
//! digit    = "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9"
//! ```
//!
//! A pixel number and an offset are at most 65535. A percent number is
//! at most 10000.
//! `!` ignores the aspect ratio, `>` only shrinks, `<` only grows, and
//! `^` fills the box. `parse` reads the text. `apply` gives the result
//! size of a resize.
// SPDX-License-Identifier: MIT

const std = @import("std");

/// The error of `parse`.
pub const Error = error{
    /// The text is empty.
    Empty,
    /// A number is missing or has no digit.
    BadNumber,
    /// A pixel number is over 65535, or a percent is over 10000.
    TooLarge,
    /// A flag repeats, or `>` and `<` are together.
    BadFlag,
    /// A character is not valid at its place.
    Unexpected,
};

/// A width or a height: a count of pixels or a percent of the source.
pub const Dimension = union(enum) {
    pixels: u32,
    percent: u32,
};

/// The result size of `apply`.
pub const Size = struct {
    width: u32,
    height: u32,
};

/// The flags of a geometry.
pub const Flags = struct {
    /// `!`: use the box size, and do not keep the aspect ratio.
    ignore_aspect: bool = false,
    /// `>`: make no resize when a side grows.
    only_shrink: bool = false,
    /// `<`: make no resize when a side shrinks.
    only_grow: bool = false,
    /// `^`: fill the box, so a side can be larger than the box.
    fill: bool = false,
};

/// A size and a place. `width` or `height` is null when the text gives
/// none. `x` and `y` are null together when there is no offset.
pub const Geometry = struct {
    width: ?Dimension = null,
    height: ?Dimension = null,
    x: ?i32 = null,
    y: ?i32 = null,
    flags: Flags = .{},
};

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

/// Reads digits at `*index`. `limit` is the largest value. It gives
/// `error.BadNumber` when there is no digit, and `error.TooLarge` when
/// the value is over `limit`.
fn parseNumber(text: []const u8, index: *usize, limit: u32) Error!u32 {
    const start = index.*;
    var value: u32 = 0;
    while (index.* < text.len and isDigit(text[index.*])) {
        value = value * 10 + (text[index.*] - '0');
        if (value > limit) return error.TooLarge;
        index.* += 1;
    }
    if (index.* == start) return error.BadNumber;
    return value;
}

fn parseFlags(text: []const u8, index: *usize, flags: *Flags) Error!void {
    while (index.* < text.len) {
        switch (text[index.*]) {
            '!' => {
                if (flags.ignore_aspect) return error.BadFlag;
                flags.ignore_aspect = true;
            },
            '>' => {
                if (flags.only_shrink or flags.only_grow) return error.BadFlag;
                flags.only_shrink = true;
            },
            '<' => {
                if (flags.only_grow or flags.only_shrink) return error.BadFlag;
                flags.only_grow = true;
            },
            '^' => {
                if (flags.fill) return error.BadFlag;
                flags.fill = true;
            },
            else => return,
        }
        index.* += 1;
    }
}

fn parseOffset(text: []const u8, index: *usize, geometry: *Geometry) Error!void {
    var values: [2]i32 = undefined;
    for (&values) |*value| {
        if (index.* >= text.len) return error.BadNumber;
        var negative = false;
        switch (text[index.*]) {
            '+' => index.* += 1,
            '-' => {
                negative = true;
                index.* += 1;
            },
            else => return error.Unexpected,
        }
        const magnitude: i32 = @intCast(try parseNumber(text, index, 65535));
        value.* = if (negative) -magnitude else magnitude;
    }
    geometry.x = values[0];
    geometry.y = values[1];
}

/// Reads a size. It gives true when the size is two pixel numbers, so an
/// offset can follow it.
fn parseSize(text: []const u8, index: *usize, geometry: *Geometry) Error!bool {
    if (text[index.*] == 'x') {
        index.* += 1;
        geometry.height = .{ .pixels = try parseNumber(text, index, 65535) };
        return false;
    }
    if (!isDigit(text[index.*])) return error.Unexpected;
    const first = try parseNumber(text, index, 65535);
    if (index.* < text.len and text[index.*] == '%') {
        index.* += 1;
        if (first > 10000) return error.TooLarge;
        geometry.width = .{ .percent = first };
        geometry.height = .{ .percent = first };
        if (index.* < text.len and text[index.*] == 'x') {
            index.* += 1;
            const second = try parseNumber(text, index, 10000);
            if (index.* >= text.len or text[index.*] != '%') return error.Unexpected;
            index.* += 1;
            geometry.height = .{ .percent = second };
        }
        return false;
    }
    geometry.width = .{ .pixels = first };
    if (index.* >= text.len or text[index.*] != 'x') return false;
    index.* += 1;
    geometry.height = .{ .pixels = try parseNumber(text, index, 65535) };
    return true;
}

/// Reads the text form of a size and a place. The file comment has the
/// grammar. It makes no allocation.
pub fn parse(text: []const u8) Error!Geometry {
    if (text.len == 0) return error.Empty;
    var geometry: Geometry = .{};
    var index: usize = 0;
    if (text[0] == '+' or text[0] == '-') {
        try parseOffset(text, &index, &geometry);
    } else {
        const pixel_pair = try parseSize(text, &index, &geometry);
        try parseFlags(text, &index, &geometry.flags);
        if (index < text.len) {
            if (!pixel_pair) return error.Unexpected;
            if (text[index] != '+' and text[index] != '-') return error.Unexpected;
            try parseOffset(text, &index, &geometry);
        }
    }
    if (index != text.len) return error.Unexpected;
    return geometry;
}

const Size64 = struct {
    width: u64,
    height: u64,
};

/// `numerator / denominator`, rounded to the nearest integer. A half
/// rounds up.
fn roundDiv(numerator: u128, denominator: u128) u64 {
    return @intCast((numerator + denominator / 2) / denominator);
}

fn scale(source: u64, percent: u32) u64 {
    return roundDiv(@as(u128, source) * percent, 100);
}

fn targetPixels(dimension: Dimension, source: u64) u64 {
    return switch (dimension) {
        .pixels => |value| value,
        .percent => |value| scale(source, value),
    };
}

/// Fits a source into a box of pixels. With `fill`, it uses the larger
/// scale, so the result covers the box.
fn fit(source_w: u64, source_h: u64, box_w: u64, box_h: u64, fill_box: bool) Size64 {
    const left = @as(u128, box_w) * source_h;
    const right = @as(u128, box_h) * source_w;
    const width_first = if (fill_box) left >= right else left <= right;
    if (width_first) {
        return .{ .width = box_w, .height = roundDiv(@as(u128, source_h) * box_w, source_w) };
    }
    return .{ .width = roundDiv(@as(u128, source_w) * box_h, source_h), .height = box_h };
}

fn toSize(width: u64, height: u64) Size {
    const max: u64 = std.math.maxInt(u32);
    return .{
        .width = @intCast(@max(1, @min(width, max))),
        .height = @intCast(@max(1, @min(height, max))),
    };
}

/// Gives the result size of a resize of a source of `source_width` by
/// `source_height`. It keeps the aspect ratio unless `ignore_aspect` is
/// set. `only_shrink` keeps the source size when a side grows.
/// `only_grow` keeps it when a side shrinks. `fill` uses the larger
/// scale of the box. Each side of the result has at least one pixel. It
/// makes no allocation.
pub fn apply(geometry: Geometry, source_width: u32, source_height: u32) Size {
    if (source_width == 0 or source_height == 0) {
        return .{ .width = source_width, .height = source_height };
    }
    const source_w: u64 = source_width;
    const source_h: u64 = source_height;
    var width = source_w;
    var height = source_h;

    if (geometry.width != null and geometry.height != null) {
        const w = geometry.width.?;
        const h = geometry.height.?;
        const both_percent = std.meta.activeTag(w) == .percent and std.meta.activeTag(h) == .percent;
        if (both_percent) {
            if (geometry.flags.ignore_aspect) {
                width = scale(source_w, w.percent);
                height = scale(source_h, h.percent);
            } else {
                const percent = if (geometry.flags.fill) @max(w.percent, h.percent) else @min(w.percent, h.percent);
                width = scale(source_w, percent);
                height = scale(source_h, percent);
            }
        } else {
            const box_w = targetPixels(w, source_w);
            const box_h = targetPixels(h, source_h);
            if (geometry.flags.ignore_aspect) {
                width = box_w;
                height = box_h;
            } else {
                const result = fit(source_w, source_h, box_w, box_h, geometry.flags.fill);
                width = result.width;
                height = result.height;
            }
        }
    } else if (geometry.width) |w| {
        width = targetPixels(w, source_w);
        if (!geometry.flags.ignore_aspect) {
            height = roundDiv(@as(u128, source_h) * width, source_w);
        }
    } else if (geometry.height) |h| {
        height = targetPixels(h, source_h);
        if (!geometry.flags.ignore_aspect) {
            width = roundDiv(@as(u128, source_w) * height, source_h);
        }
    }

    if (geometry.flags.only_shrink and (width > source_w or height > source_h)) {
        width = source_w;
        height = source_h;
    }
    if (geometry.flags.only_grow and (width < source_w or height < source_h)) {
        width = source_w;
        height = source_h;
    }
    return toSize(width, height);
}

fn p(value: u32) Dimension {
    return .{ .pixels = value };
}

fn pc(value: u32) Dimension {
    return .{ .percent = value };
}

fn g(width: ?Dimension, height: ?Dimension) Geometry {
    return .{ .width = width, .height = height };
}

fn go(width: ?Dimension, height: ?Dimension, x: i32, y: i32) Geometry {
    return .{ .width = width, .height = height, .x = x, .y = y };
}

fn gf(width: ?Dimension, height: ?Dimension, flags: Flags) Geometry {
    return .{ .width = width, .height = height, .flags = flags };
}

fn gof(width: ?Dimension, height: ?Dimension, x: i32, y: i32, flags: Flags) Geometry {
    return .{ .width = width, .height = height, .x = x, .y = y, .flags = flags };
}

const ParseCase = struct {
    text: []const u8,
    expected: union(enum) {
        ok: Geometry,
        err: anyerror,
    },
};

fn checkParse(cases: []const ParseCase) !void {
    for (cases) |case| {
        const actual = parse(case.text);
        switch (case.expected) {
            .ok => |expected| {
                const got = actual catch |err| {
                    std.debug.print("parse \"{s}\": got error {s}\n", .{ case.text, @errorName(err) });
                    return err;
                };
                std.testing.expectEqual(expected, got) catch |err| {
                    std.debug.print("parse \"{s}\"\n", .{case.text});
                    return err;
                };
            },
            .err => |expected| {
                std.testing.expectError(expected, actual) catch |err| {
                    std.debug.print("parse \"{s}\"\n", .{case.text});
                    return err;
                };
            },
        }
    }
}

test "parse: sizes and offsets" {
    const cases = [_]ParseCase{
        .{ .text = "400x300", .expected = .{ .ok = g(p(400), p(300)) } },
        .{ .text = "400", .expected = .{ .ok = g(p(400), null) } },
        .{ .text = "x300", .expected = .{ .ok = g(null, p(300)) } },
        .{ .text = "400x300+10+20", .expected = .{ .ok = go(p(400), p(300), 10, 20) } },
        .{ .text = "400x300-10-20", .expected = .{ .ok = go(p(400), p(300), -10, -20) } },
        .{ .text = "400x300+10-20", .expected = .{ .ok = go(p(400), p(300), 10, -20) } },
        .{ .text = "400x300-10+20", .expected = .{ .ok = go(p(400), p(300), -10, 20) } },
        .{ .text = "+10+20", .expected = .{ .ok = go(null, null, 10, 20) } },
        .{ .text = "-10-20", .expected = .{ .ok = go(null, null, -10, -20) } },
        .{ .text = "+0+0", .expected = .{ .ok = go(null, null, 0, 0) } },
        .{ .text = "65535x65535", .expected = .{ .ok = g(p(65535), p(65535)) } },
        .{ .text = "65535", .expected = .{ .ok = g(p(65535), null) } },
        .{ .text = "0x0", .expected = .{ .ok = g(p(0), p(0)) } },
        .{ .text = "0", .expected = .{ .ok = g(p(0), null) } },
        .{ .text = "007x008", .expected = .{ .ok = g(p(7), p(8)) } },
        .{ .text = "1x2+3+4", .expected = .{ .ok = go(p(1), p(2), 3, 4) } },
        .{ .text = "1x1+65535+65535", .expected = .{ .ok = go(p(1), p(1), 65535, 65535) } },
        .{ .text = "1x1-65535-65535", .expected = .{ .ok = go(p(1), p(1), -65535, -65535) } },
    };
    try checkParse(&cases);
}

test "parse: percents and flags" {
    const ignore: Flags = .{ .ignore_aspect = true };
    const shrink: Flags = .{ .only_shrink = true };
    const grow: Flags = .{ .only_grow = true };
    const fill: Flags = .{ .fill = true };
    const cases = [_]ParseCase{
        .{ .text = "50%", .expected = .{ .ok = g(pc(50), pc(50)) } },
        .{ .text = "50%x75%", .expected = .{ .ok = g(pc(50), pc(75)) } },
        .{ .text = "100%", .expected = .{ .ok = g(pc(100), pc(100)) } },
        .{ .text = "10000%", .expected = .{ .ok = g(pc(10000), pc(10000)) } },
        .{ .text = "0%", .expected = .{ .ok = g(pc(0), pc(0)) } },
        .{ .text = "10000%x0%", .expected = .{ .ok = g(pc(10000), pc(0)) } },
        .{ .text = "400x300!", .expected = .{ .ok = gf(p(400), p(300), ignore) } },
        .{ .text = "400x300>", .expected = .{ .ok = gf(p(400), p(300), shrink) } },
        .{ .text = "400x300<", .expected = .{ .ok = gf(p(400), p(300), grow) } },
        .{ .text = "400x300^", .expected = .{ .ok = gf(p(400), p(300), fill) } },
        .{ .text = "400x300!+10+20", .expected = .{ .ok = gof(p(400), p(300), 10, 20, ignore) } },
        .{ .text = "400x300>+10-20", .expected = .{ .ok = gof(p(400), p(300), 10, -20, shrink) } },
        .{ .text = "400!", .expected = .{ .ok = gf(p(400), null, ignore) } },
        .{ .text = "x300<", .expected = .{ .ok = gf(null, p(300), grow) } },
        .{ .text = "50%!", .expected = .{ .ok = gf(pc(50), pc(50), ignore) } },
        .{ .text = "50%x75%^", .expected = .{ .ok = gf(pc(50), pc(75), fill) } },
        .{ .text = "400x300!^", .expected = .{ .ok = gf(p(400), p(300), .{ .ignore_aspect = true, .fill = true }) } },
        .{ .text = "400x300>^", .expected = .{ .ok = gf(p(400), p(300), .{ .only_shrink = true, .fill = true }) } },
        .{ .text = "400x300<^", .expected = .{ .ok = gf(p(400), p(300), .{ .only_grow = true, .fill = true }) } },
        .{ .text = "400x300!>^", .expected = .{ .ok = gf(p(400), p(300), .{ .ignore_aspect = true, .only_shrink = true, .fill = true }) } },
        .{ .text = "400x300!<", .expected = .{ .ok = gf(p(400), p(300), .{ .ignore_aspect = true, .only_grow = true }) } },
    };
    try checkParse(&cases);
}

test "parse: errors in the size and the numbers" {
    const cases = [_]ParseCase{
        .{ .text = "", .expected = .{ .err = error.Empty } },
        .{ .text = "abc", .expected = .{ .err = error.Unexpected } },
        .{ .text = "!", .expected = .{ .err = error.Unexpected } },
        .{ .text = ">", .expected = .{ .err = error.Unexpected } },
        .{ .text = "%", .expected = .{ .err = error.Unexpected } },
        .{ .text = "x", .expected = .{ .err = error.BadNumber } },
        .{ .text = "400x", .expected = .{ .err = error.BadNumber } },
        .{ .text = "400x300+", .expected = .{ .err = error.BadNumber } },
        .{ .text = "400x300+10", .expected = .{ .err = error.BadNumber } },
        .{ .text = "400x300++10", .expected = .{ .err = error.BadNumber } },
        .{ .text = "400x300+10+", .expected = .{ .err = error.BadNumber } },
        .{ .text = "+", .expected = .{ .err = error.BadNumber } },
        .{ .text = "+10", .expected = .{ .err = error.BadNumber } },
        .{ .text = "400y300", .expected = .{ .err = error.Unexpected } },
        .{ .text = "400x300 ", .expected = .{ .err = error.Unexpected } },
        .{ .text = " 400x300", .expected = .{ .err = error.Unexpected } },
        .{ .text = "400.5x300", .expected = .{ .err = error.Unexpected } },
        .{ .text = "400x300.5", .expected = .{ .err = error.Unexpected } },
        .{ .text = "65536", .expected = .{ .err = error.TooLarge } },
        .{ .text = "65536x1", .expected = .{ .err = error.TooLarge } },
        .{ .text = "1x65536", .expected = .{ .err = error.TooLarge } },
        .{ .text = "10001%", .expected = .{ .err = error.TooLarge } },
        .{ .text = "10001%x0%", .expected = .{ .err = error.TooLarge } },
        .{ .text = "50%x10001%", .expected = .{ .err = error.TooLarge } },
        .{ .text = "1x1+65536+0", .expected = .{ .err = error.TooLarge } },
        .{ .text = "50%x75", .expected = .{ .err = error.Unexpected } },
        .{ .text = "50%x", .expected = .{ .err = error.BadNumber } },
        .{ .text = "50%x%", .expected = .{ .err = error.BadNumber } },
        .{ .text = "50%%", .expected = .{ .err = error.Unexpected } },
    };
    try checkParse(&cases);
}

test "parse: errors in the flags and the end" {
    const cases = [_]ParseCase{
        .{ .text = "400x300!!", .expected = .{ .err = error.BadFlag } },
        .{ .text = "400x300>>", .expected = .{ .err = error.BadFlag } },
        .{ .text = "400x300<<", .expected = .{ .err = error.BadFlag } },
        .{ .text = "400x300^^", .expected = .{ .err = error.BadFlag } },
        .{ .text = "400x300><", .expected = .{ .err = error.BadFlag } },
        .{ .text = "400x300<>", .expected = .{ .err = error.BadFlag } },
        .{ .text = "400x300!><", .expected = .{ .err = error.BadFlag } },
        .{ .text = "400x300+10+10!", .expected = .{ .err = error.Unexpected } },
        .{ .text = "400!x300", .expected = .{ .err = error.Unexpected } },
        .{ .text = "50%x75%extra", .expected = .{ .err = error.Unexpected } },
        .{ .text = "400x300-", .expected = .{ .err = error.BadNumber } },
        .{ .text = "400x300-10-", .expected = .{ .err = error.BadNumber } },
        .{ .text = "400x300+-10-10", .expected = .{ .err = error.BadNumber } },
        .{ .text = "400x300+10+10x", .expected = .{ .err = error.Unexpected } },
        .{ .text = "400x300+10+10+", .expected = .{ .err = error.Unexpected } },
        .{ .text = "400x300!50", .expected = .{ .err = error.Unexpected } },
        .{ .text = "400+10+10", .expected = .{ .err = error.Unexpected } },
        .{ .text = "x300+10+10", .expected = .{ .err = error.Unexpected } },
        .{ .text = "50%+10+10", .expected = .{ .err = error.Unexpected } },
        .{ .text = "50%x75%+10+10", .expected = .{ .err = error.Unexpected } },
    };
    try checkParse(&cases);
}

const ApplyCase = struct {
    text: []const u8,
    source_width: u32,
    source_height: u32,
    width: u32,
    height: u32,
};

fn checkApply(cases: []const ApplyCase) !void {
    for (cases) |case| {
        const geometry = parse(case.text) catch |err| {
            std.debug.print("apply parse \"{s}\": {s}\n", .{ case.text, @errorName(err) });
            return err;
        };
        const actual = apply(geometry, case.source_width, case.source_height);
        const expected: Size = .{ .width = case.width, .height = case.height };
        std.testing.expectEqual(expected, actual) catch |err| {
            std.debug.print("apply \"{s}\" on {d}x{d}\n", .{ case.text, case.source_width, case.source_height });
            return err;
        };
    }
}

test "apply: fit and one dimension" {
    const cases = [_]ApplyCase{
        .{ .text = "400x300", .source_width = 800, .source_height = 600, .width = 400, .height = 300 },
        .{ .text = "400x300", .source_width = 1000, .source_height = 500, .width = 400, .height = 200 },
        .{ .text = "400x300", .source_width = 200, .source_height = 100, .width = 400, .height = 200 },
        .{ .text = "400", .source_width = 800, .source_height = 600, .width = 400, .height = 300 },
        .{ .text = "400", .source_width = 1000, .source_height = 500, .width = 400, .height = 200 },
        .{ .text = "x300", .source_width = 800, .source_height = 600, .width = 400, .height = 300 },
        .{ .text = "x300", .source_width = 1000, .source_height = 500, .width = 600, .height = 300 },
        .{ .text = "50%", .source_width = 800, .source_height = 600, .width = 400, .height = 300 },
        .{ .text = "50%x75%", .source_width = 800, .source_height = 600, .width = 400, .height = 300 },
        .{ .text = "100%", .source_width = 800, .source_height = 600, .width = 800, .height = 600 },
        .{ .text = "0%", .source_width = 800, .source_height = 600, .width = 1, .height = 1 },
        .{ .text = "10000%", .source_width = 2, .source_height = 3, .width = 200, .height = 300 },
        .{ .text = "400x300!", .source_width = 1000, .source_height = 500, .width = 400, .height = 300 },
        .{ .text = "400!", .source_width = 1000, .source_height = 500, .width = 400, .height = 500 },
        .{ .text = "x300!", .source_width = 1000, .source_height = 500, .width = 1000, .height = 300 },
        .{ .text = "50%x75%!", .source_width = 800, .source_height = 600, .width = 400, .height = 450 },
        .{ .text = "50%x75%^", .source_width = 800, .source_height = 600, .width = 600, .height = 450 },
    };
    try checkApply(&cases);
}

test "apply: only shrink and only grow" {
    const cases = [_]ApplyCase{
        .{ .text = "400x300>", .source_width = 800, .source_height = 600, .width = 400, .height = 300 },
        .{ .text = "400x300>", .source_width = 200, .source_height = 100, .width = 200, .height = 100 },
        .{ .text = "400x300>", .source_width = 1000, .source_height = 100, .width = 400, .height = 40 },
        .{ .text = "400>", .source_width = 800, .source_height = 600, .width = 400, .height = 300 },
        .{ .text = "400>", .source_width = 200, .source_height = 100, .width = 200, .height = 100 },
        .{ .text = "400x300<", .source_width = 200, .source_height = 100, .width = 400, .height = 200 },
        .{ .text = "400x300<", .source_width = 800, .source_height = 600, .width = 800, .height = 600 },
        .{ .text = "400x300<", .source_width = 1000, .source_height = 100, .width = 1000, .height = 100 },
        .{ .text = "x300<", .source_width = 200, .source_height = 100, .width = 600, .height = 300 },
        .{ .text = "x300<", .source_width = 800, .source_height = 600, .width = 800, .height = 600 },
        .{ .text = "400x300!>", .source_width = 1000, .source_height = 500, .width = 400, .height = 300 },
        .{ .text = "400x300!>", .source_width = 200, .source_height = 100, .width = 200, .height = 100 },
        .{ .text = "400x300!<", .source_width = 200, .source_height = 100, .width = 400, .height = 300 },
        .{ .text = "400x300!<", .source_width = 1000, .source_height = 500, .width = 1000, .height = 500 },
    };
    try checkApply(&cases);
}

test "apply: fill" {
    const cases = [_]ApplyCase{
        .{ .text = "400x300^", .source_width = 1000, .source_height = 500, .width = 600, .height = 300 },
        .{ .text = "400x300^", .source_width = 200, .source_height = 100, .width = 600, .height = 300 },
        .{ .text = "400x300^", .source_width = 100, .source_height = 1000, .width = 400, .height = 4000 },
        .{ .text = "400x300^>", .source_width = 1000, .source_height = 500, .width = 600, .height = 300 },
        .{ .text = "400x300^>", .source_width = 200, .source_height = 100, .width = 200, .height = 100 },
        .{ .text = "400x300^<", .source_width = 1000, .source_height = 500, .width = 1000, .height = 500 },
        .{ .text = "400x300^<", .source_width = 200, .source_height = 100, .width = 600, .height = 300 },
        .{ .text = "400x300^<", .source_width = 100, .source_height = 1000, .width = 400, .height = 4000 },
        .{ .text = "400x300^", .source_width = 3, .source_height = 2, .width = 450, .height = 300 },
    };
    try checkApply(&cases);
}

test "apply: rounding, the minimum, and an offset" {
    const cases = [_]ApplyCase{
        .{ .text = "1x1", .source_width = 100, .source_height = 1, .width = 1, .height = 1 },
        .{ .text = "0x0", .source_width = 100, .source_height = 100, .width = 1, .height = 1 },
        .{ .text = "0x100", .source_width = 200, .source_height = 100, .width = 1, .height = 1 },
        .{ .text = "100x0", .source_width = 200, .source_height = 100, .width = 1, .height = 1 },
        .{ .text = "1x1!", .source_width = 100, .source_height = 100, .width = 1, .height = 1 },
        .{ .text = "400x300+10+10", .source_width = 800, .source_height = 600, .width = 400, .height = 300 },
        .{ .text = "+10+10", .source_width = 800, .source_height = 600, .width = 800, .height = 600 },
        .{ .text = "-10-10", .source_width = 800, .source_height = 600, .width = 800, .height = 600 },
        .{ .text = "100x100", .source_width = 3, .source_height = 2, .width = 100, .height = 67 },
        .{ .text = "100x100", .source_width = 2, .source_height = 3, .width = 67, .height = 100 },
        .{ .text = "3x2", .source_width = 100, .source_height = 100, .width = 2, .height = 2 },
        .{ .text = "1x1", .source_width = 1, .source_height = 8, .width = 1, .height = 1 },
        .{ .text = "10%", .source_width = 15, .source_height = 15, .width = 2, .height = 2 },
        .{ .text = "10%", .source_width = 14, .source_height = 14, .width = 1, .height = 1 },
        .{ .text = "33%", .source_width = 100, .source_height = 100, .width = 33, .height = 33 },
        .{ .text = "400x300", .source_width = 3, .source_height = 2, .width = 400, .height = 267 },
        .{ .text = "50%", .source_width = 1, .source_height = 1, .width = 1, .height = 1 },
        .{ .text = "150%", .source_width = 1, .source_height = 1, .width = 2, .height = 2 },
        .{ .text = "250%", .source_width = 1, .source_height = 1, .width = 3, .height = 3 },
        .{ .text = "1%", .source_width = 1, .source_height = 1, .width = 1, .height = 1 },
    };
    try checkApply(&cases);
}
