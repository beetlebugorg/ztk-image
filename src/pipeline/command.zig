//! The parser of a chain of commands in the path form of an image
//! service. A chain is a command name and an argument, with more pairs
//! after `/` separators:
//!
//! ```
//! resize/400x300/crop/200x200+10+10/sharpen/0x1/strip/true
//! ```
//!
//! `parse` reads the typed commands into a slice of the caller. It runs
//! no command, and it makes no allocation. The parser checks the whole
//! text for an empty segment first. Then it checks commands from left to
//! right. For one command, the order is a known name, space in `out`, a
//! repeated `format`, `quality`, or `strip`, a missing argument, then the
//! form and range of the argument.
// SPDX-License-Identifier: MIT

const std = @import("std");
const geometry = @import("geometry.zig");

/// An error of `parse`.
pub const Error = error{
    /// The text is empty.
    Empty,
    /// The text is longer than `max_text`.
    TooLong,
    /// A segment between two `/` is empty, or the text starts or ends with `/`.
    EmptySegment,
    /// A command name is not in the table.
    UnknownCommand,
    /// The text ends after a command name.
    MissingArgument,
    /// An argument does not have the form of its command.
    BadArgument,
    /// A number is over the range of its command.
    OutOfRange,
    /// `format`, `quality`, or `strip` is in the chain two times.
    Repeated,
    /// The chain has more commands than `out.len`.
    TooMany,
};

/// The largest text that `parse` reads, in bytes.
pub const max_text = 4096;

/// A decimal number with at most 3 digits after the point, as a count of
/// thousandths: "1.5" is 1500.
pub const Milli = u32;

/// The direction of a `flipflop`.
pub const Flip = enum { horizontal, vertical };

/// The format of the output image.
pub const Format = enum { jpeg, png, webp, gif, qoi, bmp, tga, ico, pnm };

/// The radius and sigma of a `sharpen`.
pub const Sharpen = struct {
    radius: Milli,
    sigma: Milli,
};

/// The brightness and contrast of a `brightness`.
pub const Brightness = struct {
    brightness: i8,
    contrast: i8,
};

/// One typed command of a chain.
pub const Command = union(enum) {
    resize: geometry.Geometry,
    thumbnail: geometry.Geometry,
    crop: geometry.Geometry,
    rotate: i16,
    flipflop: Flip,
    sharpen: Sharpen,
    brightness: Brightness,
    autolevel: bool,
    grayscale: bool,
    sepia: u8,
    invert: bool,
    strip: bool,
    format: Format,
    quality: u8,
};

/// The place of an error: the index of the byte where its segment starts,
/// and the segment text.
pub const Diagnostic = struct {
    offset: usize = 0,
    segment: []const u8 = "",
};

const CommandTag = std.meta.Tag(Command);

const Sign = enum { none, minus, plus_minus };

const Seen = struct {
    format: bool = false,
    quality: bool = false,
    strip: bool = false,
};

fn fail(diag: ?*Diagnostic, offset: usize, segment: []const u8, err: Error) Error {
    if (diag) |d| d.* = .{ .offset = offset, .segment = segment };
    return err;
}

fn emptySegment(text: []const u8) ?usize {
    if (text[0] == '/') return 0;
    if (std.mem.indexOf(u8, text, "//")) |index| return index + 1;
    if (text[text.len - 1] == '/') return text.len;
    return null;
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn parseDigits(text: []const u8, index: *usize, max_digits: usize) Error!u32 {
    var value: u32 = 0;
    var count: usize = 0;
    while (index.* < text.len and isDigit(text[index.*])) {
        count += 1;
        if (count > max_digits) return error.BadArgument;
        value = value * 10 + (text[index.*] - '0');
        index.* += 1;
    }
    if (count == 0) return error.BadArgument;
    return value;
}

fn parseInteger(text: []const u8, index: *usize, signs: Sign) Error!i32 {
    var negative = false;
    if (index.* < text.len) {
        if (text[index.*] == '-' and signs != .none) {
            negative = true;
            index.* += 1;
        } else if (text[index.*] == '+' and signs == .plus_minus) {
            index.* += 1;
        }
    }
    const magnitude: i32 = @intCast(try parseDigits(text, index, 3));
    return if (negative) -magnitude else magnitude;
}

fn parseIntegerArgument(text: []const u8, signs: Sign) Error!i32 {
    var index: usize = 0;
    const value = try parseInteger(text, &index, signs);
    if (index != text.len) return error.BadArgument;
    return value;
}

fn parseDecimal(text: []const u8, index: *usize) Error!u32 {
    const integer = try parseDigits(text, index, 3);
    var milli = integer * 1000;
    if (index.* < text.len and text[index.*] == '.') {
        index.* += 1;
        const start = index.*;
        const fraction = try parseDigits(text, index, 3);
        milli += switch (index.* - start) {
            1 => fraction * 100,
            2 => fraction * 10,
            else => fraction,
        };
    }
    return milli;
}

fn parseBool(text: []const u8) Error!bool {
    if (std.mem.eql(u8, text, "true")) return true;
    if (std.mem.eql(u8, text, "false")) return false;
    return error.BadArgument;
}

fn parseFormat(text: []const u8) Error!Format {
    if (std.mem.eql(u8, text, "jpeg") or std.mem.eql(u8, text, "jpg")) return .jpeg;
    if (std.mem.eql(u8, text, "png")) return .png;
    if (std.mem.eql(u8, text, "webp")) return .webp;
    if (std.mem.eql(u8, text, "gif")) return .gif;
    if (std.mem.eql(u8, text, "qoi")) return .qoi;
    if (std.mem.eql(u8, text, "bmp")) return .bmp;
    if (std.mem.eql(u8, text, "tga")) return .tga;
    if (std.mem.eql(u8, text, "ico")) return .ico;
    if (std.mem.eql(u8, text, "pnm")) return .pnm;
    return error.BadArgument;
}

fn parseGeometry(text: []const u8) Error!geometry.Geometry {
    return geometry.parse(text) catch return error.BadArgument;
}

fn hasFlags(flags: geometry.Flags) bool {
    return flags.ignore_aspect or flags.only_shrink or flags.only_grow or flags.fill;
}

fn isPixels(dimension: geometry.Dimension) bool {
    return std.meta.activeTag(dimension) == .pixels;
}

fn isRepeat(seen: *Seen, tag: CommandTag) bool {
    switch (tag) {
        .format => {
            if (seen.format) return true;
            seen.format = true;
        },
        .quality => {
            if (seen.quality) return true;
            seen.quality = true;
        },
        .strip => {
            if (seen.strip) return true;
            seen.strip = true;
        },
        else => {},
    }
    return false;
}

fn parseArgument(tag: CommandTag, text: []const u8) Error!Command {
    switch (tag) {
        .resize => {
            const value = try parseGeometry(text);
            if ((value.width == null and value.height == null) or
                value.x != null or value.y != null)
            {
                return error.BadArgument;
            }
            return .{ .resize = value };
        },
        .thumbnail => {
            const value = try parseGeometry(text);
            if (value.width == null or value.height == null or
                !isPixels(value.width.?) or !isPixels(value.height.?) or
                value.x != null or value.y != null or hasFlags(value.flags))
            {
                return error.BadArgument;
            }
            return .{ .thumbnail = value };
        },
        .crop => {
            var value = try parseGeometry(text);
            if (value.width == null or value.height == null or
                !isPixels(value.width.?) or !isPixels(value.height.?) or
                hasFlags(value.flags))
            {
                return error.BadArgument;
            }
            if (value.x == null) {
                value.x = 0;
                value.y = 0;
            }
            return .{ .crop = value };
        },
        .rotate => {
            const value = try parseIntegerArgument(text, .minus);
            if (value < -360 or value > 360) return error.OutOfRange;
            return .{ .rotate = @intCast(value) };
        },
        .flipflop => {
            if (std.mem.eql(u8, text, "horizontal")) return .{ .flipflop = .horizontal };
            if (std.mem.eql(u8, text, "vertical")) return .{ .flipflop = .vertical };
            return error.BadArgument;
        },
        .sharpen => {
            var index: usize = 0;
            const radius = try parseDecimal(text, &index);
            if (index >= text.len or text[index] != 'x') return error.BadArgument;
            index += 1;
            const sigma = try parseDecimal(text, &index);
            if (index != text.len) return error.BadArgument;
            if (radius > 100_000 or sigma > 100_000) return error.OutOfRange;
            return .{ .sharpen = .{ .radius = radius, .sigma = sigma } };
        },
        .brightness => {
            var index: usize = 0;
            const brightness = try parseInteger(text, &index, .plus_minus);
            if (index >= text.len or text[index] != 'x') return error.BadArgument;
            index += 1;
            const contrast = try parseInteger(text, &index, .plus_minus);
            if (index != text.len) return error.BadArgument;
            if (brightness < -100 or brightness > 100 or
                contrast < -100 or contrast > 100)
            {
                return error.OutOfRange;
            }
            return .{ .brightness = .{
                .brightness = @intCast(brightness),
                .contrast = @intCast(contrast),
            } };
        },
        .autolevel => return .{ .autolevel = try parseBool(text) },
        .grayscale => return .{ .grayscale = try parseBool(text) },
        .sepia => {
            const value = try parseIntegerArgument(text, .none);
            if (value < 0 or value > 100) return error.OutOfRange;
            return .{ .sepia = @intCast(value) };
        },
        .invert => return .{ .invert = try parseBool(text) },
        .strip => return .{ .strip = try parseBool(text) },
        .format => return .{ .format = try parseFormat(text) },
        .quality => {
            const value = try parseIntegerArgument(text, .none);
            if (value < 1 or value > 100) return error.OutOfRange;
            return .{ .quality = @intCast(value) };
        },
    }
}

/// Reads the chain into `out` and gives the used part of `out`. When it
/// gives an error and `diag` is not null, it fills `diag`. It makes no
/// allocation.
pub fn parse(text: []const u8, out: []Command, diag: ?*Diagnostic) Error![]Command {
    if (diag) |d| d.* = .{};
    if (text.len == 0) return fail(diag, 0, text, error.Empty);
    if (text.len > max_text) return fail(diag, 0, text, error.TooLong);
    if (emptySegment(text)) |offset| {
        return fail(diag, offset, text[offset..offset], error.EmptySegment);
    }

    var seen = Seen{};
    var index: usize = 0;
    var count: usize = 0;
    while (index < text.len) {
        const name_start = index;
        const name_end = std.mem.indexOfScalarPos(u8, text, index, '/') orelse text.len;
        const name = text[name_start..name_end];
        if (name.len == 0) return fail(diag, name_start, name, error.EmptySegment);

        const tag = std.meta.stringToEnum(CommandTag, name) orelse
            return fail(diag, name_start, name, error.UnknownCommand);
        if (count >= out.len) return fail(diag, name_start, name, error.TooMany);
        if (isRepeat(&seen, tag)) {
            return fail(diag, name_start, name, error.Repeated);
        }
        if (name_end == text.len) {
            return fail(diag, name_start, name, error.MissingArgument);
        }

        const arg_start = name_end + 1;
        const arg_end = std.mem.indexOfScalarPos(u8, text, arg_start, '/') orelse text.len;
        const arg = text[arg_start..arg_end];
        if (arg.len == 0) return fail(diag, arg_start, arg, error.EmptySegment);

        const command = parseArgument(tag, arg) catch |err|
            return fail(diag, arg_start, arg, err);
        out[count] = command;
        count += 1;
        index = if (arg_end < text.len) arg_end + 1 else text.len;
    }
    return out[0..count];
}

fn px(value: u32) geometry.Dimension {
    return .{ .pixels = value };
}

fn pc(value: u32) geometry.Dimension {
    return .{ .percent = value };
}

fn geo(width: ?geometry.Dimension, height: ?geometry.Dimension) geometry.Geometry {
    return .{ .width = width, .height = height };
}

fn geoOffset(
    width: ?geometry.Dimension,
    height: ?geometry.Dimension,
    x: i32,
    y: i32,
) geometry.Geometry {
    return .{ .width = width, .height = height, .x = x, .y = y };
}

fn geoFlags(
    width: ?geometry.Dimension,
    height: ?geometry.Dimension,
    flags: geometry.Flags,
) geometry.Geometry {
    return .{ .width = width, .height = height, .flags = flags };
}

const Expected = union(enum) {
    ok: []const Command,
    err: Error,
};

const Case = struct {
    text: []const u8,
    expected: Expected,
};

fn checkCases(cases: []const Case) !void {
    for (cases) |case| {
        var storage: [16]Command = undefined;
        var diag: Diagnostic = .{};
        const result = parse(case.text, &storage, &diag);
        switch (case.expected) {
            .ok => |expected| {
                const actual = result catch |err| {
                    std.debug.print("parse \"{s}\": unexpected {s}\n", .{ case.text, @errorName(err) });
                    return err;
                };
                try std.testing.expectEqual(expected.len, actual.len);
                for (expected, actual, 0..) |want, got, i| {
                    std.testing.expectEqual(want, got) catch |err| {
                        std.debug.print("parse \"{s}\", command {d}\n", .{ case.text, i });
                        return err;
                    };
                }
            },
            .err => |expected| {
                std.testing.expectError(expected, result) catch |err| {
                    std.debug.print("parse \"{s}\"\n", .{case.text});
                    return err;
                };
            },
        }
    }
}

test "command: the table of chains" {
    var long_bytes: [max_text + 1]u8 = @splat('a');
    const long_text: []const u8 = &long_bytes;
    const cases = [_]Case{
        .{ .text = "resize/400x300", .expected = .{ .ok = &.{
            .{ .resize = geo(px(400), px(300)) },
        } } },
        .{ .text = "resize/400x300/crop/200x200+10+10/sharpen/0x1/strip/true/format/webp/quality/80", .expected = .{ .ok = &.{
            .{ .resize = geo(px(400), px(300)) },
            .{ .crop = geoOffset(px(200), px(200), 10, 10) },
            .{ .sharpen = .{ .radius = 0, .sigma = 1000 } },
            .{ .strip = true },
            .{ .format = .webp },
            .{ .quality = 80 },
        } } },
        .{ .text = "resize/50%", .expected = .{ .ok = &.{
            .{ .resize = geo(pc(50), pc(50)) },
        } } },
        .{ .text = "resize/400x300^", .expected = .{ .ok = &.{
            .{ .resize = geoFlags(px(400), px(300), .{ .fill = true }) },
        } } },
        .{ .text = "thumbnail/100x100", .expected = .{ .ok = &.{
            .{ .thumbnail = geo(px(100), px(100)) },
        } } },
        .{ .text = "crop/10x20", .expected = .{ .ok = &.{
            .{ .crop = geoOffset(px(10), px(20), 0, 0) },
        } } },
        .{ .text = "rotate/-90", .expected = .{ .ok = &.{.{ .rotate = -90 }} } },
        .{ .text = "rotate/360", .expected = .{ .ok = &.{.{ .rotate = 360 }} } },
        .{ .text = "flipflop/vertical", .expected = .{ .ok = &.{.{ .flipflop = .vertical }} } },
        .{ .text = "brightness/-10x+20", .expected = .{ .ok = &.{
            .{ .brightness = .{ .brightness = -10, .contrast = 20 } },
        } } },
        .{ .text = "autolevel/true", .expected = .{ .ok = &.{.{ .autolevel = true }} } },
        .{ .text = "grayscale/false", .expected = .{ .ok = &.{.{ .grayscale = false }} } },
        .{ .text = "sepia/80", .expected = .{ .ok = &.{.{ .sepia = 80 }} } },
        .{ .text = "invert/true", .expected = .{ .ok = &.{.{ .invert = true }} } },
        .{ .text = "format/jpg", .expected = .{ .ok = &.{.{ .format = .jpeg }} } },
        .{ .text = "quality/1", .expected = .{ .ok = &.{.{ .quality = 1 }} } },
        .{ .text = "quality/100", .expected = .{ .ok = &.{.{ .quality = 100 }} } },
        .{ .text = "sharpen/0.5x1.125", .expected = .{ .ok = &.{
            .{ .sharpen = .{ .radius = 500, .sigma = 1125 } },
        } } },
        .{ .text = "resize/400", .expected = .{ .ok = &.{
            .{ .resize = geo(px(400), null) },
        } } },
        .{ .text = "resize/x300", .expected = .{ .ok = &.{
            .{ .resize = geo(null, px(300)) },
        } } },
        .{ .text = "resize/400x300!", .expected = .{ .ok = &.{
            .{ .resize = geoFlags(px(400), px(300), .{ .ignore_aspect = true }) },
        } } },
        .{ .text = "resize/50%x75%^", .expected = .{ .ok = &.{
            .{ .resize = geoFlags(pc(50), pc(75), .{ .fill = true }) },
        } } },
        .{ .text = "crop/10x20+3-4", .expected = .{ .ok = &.{
            .{ .crop = geoOffset(px(10), px(20), 3, -4) },
        } } },
        .{ .text = "rotate/-360", .expected = .{ .ok = &.{.{ .rotate = -360 }} } },
        .{ .text = "rotate/0", .expected = .{ .ok = &.{.{ .rotate = 0 }} } },
        .{ .text = "rotate/007", .expected = .{ .ok = &.{.{ .rotate = 7 }} } },
        .{ .text = "flipflop/horizontal", .expected = .{ .ok = &.{.{ .flipflop = .horizontal }} } },
        .{ .text = "sharpen/0x100", .expected = .{ .ok = &.{
            .{ .sharpen = .{ .radius = 0, .sigma = 100_000 } },
        } } },
        .{ .text = "sharpen/100x0.125", .expected = .{ .ok = &.{
            .{ .sharpen = .{ .radius = 100_000, .sigma = 125 } },
        } } },
        .{ .text = "brightness/+100x-100", .expected = .{ .ok = &.{
            .{ .brightness = .{ .brightness = 100, .contrast = -100 } },
        } } },
        .{ .text = "brightness/007x-0", .expected = .{ .ok = &.{
            .{ .brightness = .{ .brightness = 7, .contrast = 0 } },
        } } },
        .{ .text = "autolevel/false", .expected = .{ .ok = &.{.{ .autolevel = false }} } },
        .{ .text = "grayscale/true", .expected = .{ .ok = &.{.{ .grayscale = true }} } },
        .{ .text = "invert/false", .expected = .{ .ok = &.{.{ .invert = false }} } },
        .{ .text = "strip/false", .expected = .{ .ok = &.{.{ .strip = false }} } },
        .{ .text = "sepia/0", .expected = .{ .ok = &.{.{ .sepia = 0 }} } },
        .{ .text = "sepia/100", .expected = .{ .ok = &.{.{ .sepia = 100 }} } },
        .{ .text = "sepia/007", .expected = .{ .ok = &.{.{ .sepia = 7 }} } },
        .{ .text = "format/jpeg", .expected = .{ .ok = &.{.{ .format = .jpeg }} } },
        .{ .text = "format/png", .expected = .{ .ok = &.{.{ .format = .png }} } },
        .{ .text = "format/gif", .expected = .{ .ok = &.{.{ .format = .gif }} } },
        .{ .text = "format/qoi", .expected = .{ .ok = &.{.{ .format = .qoi }} } },
        .{ .text = "format/bmp", .expected = .{ .ok = &.{.{ .format = .bmp }} } },
        .{ .text = "format/tga", .expected = .{ .ok = &.{.{ .format = .tga }} } },
        .{ .text = "format/ico", .expected = .{ .ok = &.{.{ .format = .ico }} } },
        .{ .text = "format/pnm", .expected = .{ .ok = &.{.{ .format = .pnm }} } },
        .{ .text = "quality/001", .expected = .{ .ok = &.{.{ .quality = 1 }} } },
        .{ .text = "resize/10/resize/20", .expected = .{ .ok = &.{
            .{ .resize = geo(px(10), null) },
            .{ .resize = geo(px(20), null) },
        } } },
        .{ .text = "", .expected = .{ .err = error.Empty } },
        .{ .text = long_text, .expected = .{ .err = error.TooLong } },
        .{ .text = "/resize/400", .expected = .{ .err = error.EmptySegment } },
        .{ .text = "resize/400/", .expected = .{ .err = error.EmptySegment } },
        .{ .text = "resize//400", .expected = .{ .err = error.EmptySegment } },
        .{ .text = "resize", .expected = .{ .err = error.MissingArgument } },
        .{ .text = "resize/400/crop", .expected = .{ .err = error.MissingArgument } },
        .{ .text = "Resize/400", .expected = .{ .err = error.UnknownCommand } },
        .{ .text = "watermark/50", .expected = .{ .err = error.UnknownCommand } },
        .{ .text = "blur/1", .expected = .{ .err = error.UnknownCommand } },
        .{ .text = "//", .expected = .{ .err = error.EmptySegment } },
        .{ .text = "blur/1/", .expected = .{ .err = error.EmptySegment } },
        .{ .text = "format/png/format//x", .expected = .{ .err = error.EmptySegment } },
        .{ .text = "resize/400//crop/1", .expected = .{ .err = error.EmptySegment } },
        .{ .text = "resize/abc", .expected = .{ .err = error.BadArgument } },
        .{ .text = "resize/400x300+10+10", .expected = .{ .err = error.BadArgument } },
        .{ .text = "thumbnail/100", .expected = .{ .err = error.BadArgument } },
        .{ .text = "thumbnail/100x100!", .expected = .{ .err = error.BadArgument } },
        .{ .text = "crop/50%x50%", .expected = .{ .err = error.BadArgument } },
        .{ .text = "crop/10x10>", .expected = .{ .err = error.BadArgument } },
        .{ .text = "rotate/361", .expected = .{ .err = error.OutOfRange } },
        .{ .text = "rotate/1000", .expected = .{ .err = error.BadArgument } },
        .{ .text = "rotate/+90", .expected = .{ .err = error.BadArgument } },
        .{ .text = "rotate/9.5", .expected = .{ .err = error.BadArgument } },
        .{ .text = "flipflop/both", .expected = .{ .err = error.BadArgument } },
        .{ .text = "sharpen/1", .expected = .{ .err = error.BadArgument } },
        .{ .text = "sharpen/101x1", .expected = .{ .err = error.OutOfRange } },
        .{ .text = "sharpen/1.x1", .expected = .{ .err = error.BadArgument } },
        .{ .text = "sharpen/1.2345x1", .expected = .{ .err = error.BadArgument } },
        .{ .text = "brightness/101x0", .expected = .{ .err = error.OutOfRange } },
        .{ .text = "brightness/10", .expected = .{ .err = error.BadArgument } },
        .{ .text = "autolevel/yes", .expected = .{ .err = error.BadArgument } },
        .{ .text = "strip/TRUE", .expected = .{ .err = error.BadArgument } },
        .{ .text = "sepia/101", .expected = .{ .err = error.OutOfRange } },
        .{ .text = "format/tiff", .expected = .{ .err = error.BadArgument } },
        .{ .text = "quality/0", .expected = .{ .err = error.OutOfRange } },
        .{ .text = "quality/101", .expected = .{ .err = error.OutOfRange } },
        .{ .text = "quality/-5", .expected = .{ .err = error.BadArgument } },
        .{ .text = "format/png/format/webp", .expected = .{ .err = error.Repeated } },
        .{ .text = "format/png/format/tiff", .expected = .{ .err = error.Repeated } },
        .{ .text = "format/png/format", .expected = .{ .err = error.Repeated } },
        .{ .text = "quality/80/quality/90", .expected = .{ .err = error.Repeated } },
        .{ .text = "strip/true/strip/false", .expected = .{ .err = error.Repeated } },
        .{ .text = "format/png/resize/10/format/webp", .expected = .{ .err = error.Repeated } },
        .{ .text = "resize/+10+10", .expected = .{ .err = error.BadArgument } },
        .{ .text = "resize/400x300+10", .expected = .{ .err = error.BadArgument } },
        .{ .text = "thumbnail/100x100+1+1", .expected = .{ .err = error.BadArgument } },
        .{ .text = "thumbnail/50%x50%", .expected = .{ .err = error.BadArgument } },
        .{ .text = "crop/10", .expected = .{ .err = error.BadArgument } },
        .{ .text = "crop/+1+2", .expected = .{ .err = error.BadArgument } },
        .{ .text = "rotate/-361", .expected = .{ .err = error.OutOfRange } },
        .{ .text = "rotate/0000", .expected = .{ .err = error.BadArgument } },
        .{ .text = "rotate/-", .expected = .{ .err = error.BadArgument } },
        .{ .text = "sharpen/100.001x1", .expected = .{ .err = error.OutOfRange } },
        .{ .text = "sharpen/1x101", .expected = .{ .err = error.OutOfRange } },
        .{ .text = "sharpen/1.2.3x1", .expected = .{ .err = error.BadArgument } },
        .{ .text = "brightness/-101x0", .expected = .{ .err = error.OutOfRange } },
        .{ .text = "brightness/1000x0", .expected = .{ .err = error.BadArgument } },
        .{ .text = "brightness/10x", .expected = .{ .err = error.BadArgument } },
        .{ .text = "sepia/-1", .expected = .{ .err = error.BadArgument } },
        .{ .text = "sepia/1000", .expected = .{ .err = error.BadArgument } },
        .{ .text = "sepia/999", .expected = .{ .err = error.OutOfRange } },
        .{ .text = "quality/000", .expected = .{ .err = error.OutOfRange } },
        .{ .text = "quality/1000", .expected = .{ .err = error.BadArgument } },
        .{ .text = "format/JPEG", .expected = .{ .err = error.BadArgument } },
    };
    try checkCases(&cases);
}

test "command: an out that is too small gives TooMany" {
    var storage: [3]Command = undefined;
    const text = "resize/10/crop/10x10/rotate/90";
    try std.testing.expectError(error.TooMany, parse(text, storage[0..2], null));
    try std.testing.expectError(
        error.TooMany,
        parse("resize/10/crop/10x10/rotate/bad", storage[0..2], null),
    );
    const commands = try parse(text, &storage, null);
    try std.testing.expectEqual(@as(usize, 3), commands.len);

    var empty: [0]Command = undefined;
    try std.testing.expectError(error.TooMany, parse("resize/10", &empty, null));
}

test "command: the diagnostic points at the segment of the error" {
    var storage: [8]Command = undefined;
    var diag: Diagnostic = .{};

    try std.testing.expectError(
        error.BadArgument,
        parse("resize/400/crop/bad", &storage, &diag),
    );
    try std.testing.expectEqual(@as(usize, 16), diag.offset);
    try std.testing.expectEqualStrings("bad", diag.segment);

    diag = .{};
    try std.testing.expectError(
        error.UnknownCommand,
        parse("resize/400/blur/1", &storage, &diag),
    );
    try std.testing.expectEqual(@as(usize, 11), diag.offset);
    try std.testing.expectEqualStrings("blur", diag.segment);
}

test "command: each prefix of the full example is safe" {
    const full = "resize/400x300/crop/200x200+10+10/sharpen/0x1/strip/true/format/webp/quality/80";
    const argument_ends = [_]usize{ 14, 33, 45, 56, 68, 79 };
    try std.testing.expectEqual(full.len, argument_ends[argument_ends.len - 1]);

    for (0..full.len + 1) |len| {
        var storage: [16]Command = undefined;
        var diag: Diagnostic = .{};
        const result = parse(full[0..len], &storage, &diag);
        if (std.mem.indexOfScalar(usize, &argument_ends, len)) |end_index| {
            const commands = try result;
            try std.testing.expectEqual(end_index + 1, commands.len);
        } else {
            _ = result catch {};
        }
    }
}

test "command: random and mutated chains never crash" {
    const seeds = [_][]const u8{
        "resize/400x300/crop/200x200+10+10/sharpen/0x1/strip/true/format/webp/quality/80",
        "thumbnail/100x100/rotate/-90/flipflop/vertical/brightness/-10x+20/sepia/80",
        "resize/50%x75%^/autolevel/true/grayscale/false/invert/true/sharpen/0.5x1.125",
    };
    const alphabet = "/x%+-.!<>^0123456789abcdefrstuvz";
    var prng = std.Random.DefaultPrng.init(0x434D4453);
    const random = prng.random();
    var buffer: [160]u8 = undefined;
    var storage: [8]Command = undefined;
    for (0..5000) |_| {
        const seed = seeds[random.uintLessThan(usize, seeds.len)];
        var len = random.uintAtMost(usize, seed.len);
        @memcpy(buffer[0..len], seed[0..len]);
        for (0..random.uintAtMost(usize, 4)) |_| {
            const c = alphabet[random.uintLessThan(usize, alphabet.len)];
            switch (random.uintLessThan(u8, 3)) {
                0 => if (len > 0) {
                    buffer[random.uintLessThan(usize, len)] = c;
                },
                1 => if (len < buffer.len) {
                    const at = random.uintAtMost(usize, len);
                    std.mem.copyBackwards(u8, buffer[at + 1 .. len + 1], buffer[at..len]);
                    buffer[at] = c;
                    len += 1;
                },
                else => if (len > 0) {
                    const at = random.uintLessThan(usize, len);
                    std.mem.copyForwards(u8, buffer[at .. len - 1], buffer[at + 1 .. len]);
                    len -= 1;
                },
            }
        }
        const text = buffer[0..len];
        const out = storage[0..random.uintAtMost(usize, storage.len)];
        var diag: Diagnostic = .{};
        if (parse(text, out, &diag)) |commands| {
            try std.testing.expect(commands.len <= out.len);
        } else |_| {
            try std.testing.expect(diag.offset <= text.len);
            try std.testing.expect(diag.offset + diag.segment.len <= text.len);
            if (diag.segment.len > 0) {
                try std.testing.expectEqual(@intFromPtr(text.ptr) + diag.offset, @intFromPtr(diag.segment.ptr));
            }
        }
    }
}
