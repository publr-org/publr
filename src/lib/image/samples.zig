//! Small image files for the tests of everything that reads them. The moving GIF is written
//! here; the others are real files, made by Apple's and Google's own encoders.

const std = @import("std");

pub const webp_transparent = @embedFile("samples/transparent.webp");
pub const webp_moving = @embedFile("samples/moving.webp");
pub const avif = @embedFile("samples/photo.avif");
pub const avif_transparent = @embedFile("samples/transparent.avif");
/// 1280 x 1280 of one colour, so few bytes stand for many pixels.
pub const avif_flat = @embedFile("samples/flat.avif");
pub const bmp = @embedFile("samples/photo.bmp");
pub const ico = @embedFile("samples/icon.ico");

/// 4 x 4, for ever: all red for 100 ms, a blue square of 2 x 2 at the top left that clears
/// itself, one blue pixel at the bottom right.
pub const moving_gif = head ++
    picture(0, .{ 0, 0, 4, 4 }, &@as([16]u3, @splat(1))) ++
    picture(2, .{ 0, 0, 2, 2 }, &.{ 2, 2, 2, 2 }) ++
    picture(0, .{ 3, 3, 1, 1 }, &.{2}) ++
    ";";

/// Three pictures, 1 x 1, none wide and 1 x 1: the first two with a code past the pixels
/// that means nothing.
pub const overfull_gif = head ++
    "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00" ++ unknown_code ++
    "\x2c\x00\x00\x00\x00\x00\x00\x04\x00\x00" ++ unknown_code ++
    picture(0, .{ 3, 3, 1, 1 }, &.{2}) ++
    ";";

/// Clear, 1, and 7 where 6 is the largest there can be: three bits each.
const unknown_code = "\x02\x02\xcc\x01\x00";

const head = "GIF89a\x04\x00\x04\x00\x81\x00\x00" ++
    "\x00\x00\x00\xff\x00\x00\x00\x00\xff\xff\xff\xff" ++
    "\x21\xff\x0bNETSCAPE2.0\x03\x01\x00\x00\x00";

fn picture(
    comptime disposal: u8,
    comptime area: [4]u8,
    comptime colors: []const u3,
) []const u8 {
    std.debug.assert(colors.len == @as(usize, area[2]) * area[3]);

    comptime {
        const control = [_]u8{ 0x21, 0xf9, 4, disposal << 2, 10, 0, 0, 0 };
        const place = [_]u8{ 0x2c, area[0], 0, area[1], 0, area[2], 0, area[3], 0, 0 };
        const data = packed_codes(colors);

        return &control ++ &place ++ &[_]u8{ 2, data.len } ++ data ++ &[_]u8{0};
    }
}

/// Codes of three bits all along: a clear code before every second pixel keeps them so.
fn packed_codes(comptime colors: []const u3) []const u8 {
    std.debug.assert(colors.len <= 16);

    comptime {
        var bits: u128 = 0;
        var len: u32 = 0;

        for (colors, 0..) |color, index| {
            if (index % 2 == 0) {
                bits |= @as(u128, 4) << len;
                len += 3;
            }

            bits |= @as(u128, color) << len;
            len += 3;
        }

        bits |= @as(u128, 5) << len;
        len += 3;

        var bytes: [(len + 7) / 8]u8 = undefined;

        for (&bytes, 0..) |*byte, index| {
            byte.* = @truncate(bits >> (index * 8));
        }

        const written = bytes;

        return &written;
    }
}

/// A small picture first, then a larger one: 2 x 2 in 24 bits, red, whose mask leaves out
/// the bottom left pixel.
pub const ico_masked = "\x00\x00\x01\x00\x02\x00" ++
    entry(1, 38, 48) ++ entry(2, 38 + 48, 64) ++
    dib(1) ++ "\x00\x00\xff\x00" ++ "\x00\x00\x00\x00" ++
    dib(2) ++ red_row ++ red_row ++ "\x80\x00\x00\x00\x00\x00\x00\x00";

const red_row = "\x00\x00\xff\x00\x00\xff\x00\x00";

fn entry(comptime side: u8, comptime offset: u32, comptime len: u32) *const [16]u8 {
    std.debug.assert(side > 0 and offset > 0);

    return &([_]u8{ side, side, 0, 0, 1, 0, 24, 0 } ++
        @as([4]u8, @bitCast(len)) ++ @as([4]u8, @bitCast(offset)));
}

fn dib(comptime side: u8) *const [40]u8 {
    std.debug.assert(side > 0);

    return &([_]u8{ 40, 0, 0, 0, side, 0, 0, 0, side * 2, 0, 0, 0, 1, 0, 24, 0 } ++
        @as([24]u8, @splat(0)));
}
