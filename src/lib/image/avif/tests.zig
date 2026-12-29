const std = @import("std");
const image = @import("../../image.zig");
const samples = @import("../samples.zig");
const avif = @import("../avif.zig");

const allocator = std.testing.allocator;

/// Where `samples.avif` says how long its picture's data is, and where that data starts;
/// it ends with the file.
const length_at: u32 = 0x13d;
const data_at: u32 = 0x151;
/// Where the samples say their sizes: the one picture's, a tile's and all tiles' together.
const picture_at: u32 = 213;
const tile_at: u32 = 444;
const whole_at: u32 = 464;
/// Where the tiles' grid says the width and height of the whole again, 16 bits each.
const grid_at: u32 = 616;

test "decode: tiles larger than their file says are not all read" {
    var whole = try avif.decode(allocator, samples.avif_flat);
    defer whole.deinit(allocator);

    try std.testing.expectEqual(@as(u32, 1280), whole.width);

    const source = try allocator.dupe(u8, samples.avif_flat);
    defer allocator.free(source);

    // Nine tiles of 512 x 512, said to be of 64 x 64.
    try expect_side(source, tile_at, 512);
    try expect_side(source, whole_at, 1280);
    with_sides(source, tile_at, 64, 64);
    with_sides(source, whole_at, 160, 160);
    try std.testing.expectEqualStrings("\x05\x00\x05\x00", source[grid_at..][0..4]);
    source[grid_at..][0..4].* = "\x00\xa0\x00\xa0".*;

    const said = (try image.size_of(source)).?;

    try std.testing.expectEqual(@as(u32, 160), said.width);
    try std.testing.expectError(error.Decode, avif.decode(allocator, source));
    try expect_as_it_is(source);
}

test "decode: a few pictures in one file's data are read, any number is not" {
    for ([_]u32{ 2, 500 }) |times| {
        const source = try repeated(times);
        defer allocator.free(source);

        if (times == 2) {
            var pixels = try avif.decode(allocator, source);
            defer pixels.deinit(allocator);

            try std.testing.expect(pixels.width > 0);
        } else {
            try std.testing.expectError(error.Decode, avif.decode(allocator, source));
            try expect_as_it_is(source);
        }
    }
}

test "decode: more pixels than are read, though the server resizes as many of other types" {
    const source = try allocator.dupe(u8, samples.avif);
    defer allocator.free(source);

    try expect_side(source, picture_at, 32);
    with_sides(source, picture_at, 6000, 5000);

    const said = (try image.size_of(source)).?;
    const pixels = @as(u64, said.width) * said.height;

    try std.testing.expect(pixels > avif.pixels_max and pixels < image.pixels_max);
    try std.testing.expectError(error.TooLarge, avif.decode(allocator, source));
    try expect_as_it_is(source);
}

test "decode: damaged data under a sound header" {
    var made: u32 = 0;

    for (data_at..samples.avif.len) |at| {
        const source = try allocator.dupe(u8, samples.avif);
        defer allocator.free(source);

        source[at] ^= 0xff;

        var pixels = avif.decode(allocator, source) catch |err| {
            try std.testing.expectEqual(error.Decode, err);
            continue;
        };
        defer pixels.deinit(allocator);

        made += 1;
    }

    // AV1 keeps no checksum, so some of it reads as another picture.
    try std.testing.expect(made < samples.avif.len - data_at);
}

fn expect_as_it_is(source: []const u8) !void {
    std.debug.assert(source.len > 0);

    try std.testing.expect(try image.copy_of(allocator, source, .{
        .width = 8,
        .format = .webp,
    }) == null);
}

fn expect_side(source: []const u8, at: u32, side: u32) !void {
    std.debug.assert(at + 16 <= source.len);

    try std.testing.expectEqualStrings("ispe", source[at..][0..4]);
    try std.testing.expectEqual(side, std.mem.readInt(u32, source[at + 8 ..][0..4], .big));
}

fn with_sides(source: []u8, at: u32, width: u32, height: u32) void {
    std.debug.assert(at + 16 <= source.len);
    std.debug.assert(width > 0 and height > 0);

    std.mem.writeInt(u32, source[at + 8 ..][0..4], width, .big);
    std.mem.writeInt(u32, source[at + 12 ..][0..4], height, .big);
}

/// `samples.avif` with its picture's data so many times over, all of it the one picture's.
fn repeated(times: u32) ![]u8 {
    std.debug.assert(times > 0);

    const data = samples.avif[data_at..];
    const head = samples.avif[0..data_at];
    const source = try allocator.alloc(u8, head.len + data.len * times);

    @memcpy(source[0..head.len], head);

    for (0..times) |index| {
        @memcpy(source[head.len + data.len * index ..][0..data.len], data);
    }

    const length: u32 = @intCast(data.len * times);

    std.debug.assert(std.mem.readInt(u32, head[length_at..][0..4], .big) == data.len);
    std.mem.writeInt(u32, source[length_at..][0..4], length, .big);
    std.mem.writeInt(u64, source[data_at - 8 ..][0..8], length + 16, .big);

    return source;
}
