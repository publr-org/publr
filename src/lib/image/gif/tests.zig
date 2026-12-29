const std = @import("std");
const Gif = @import("../gif.zig");
const samples = @import("../samples.zig");

test "Row.shown: an interlaced picture's rows each land once" {
    for ([_]u32{ 1, 2, 3, 5, 8, 9, 17 }) |height| {
        var seen: [17]bool = @splat(false);

        for (0..height) |number| {
            const row: Gif.Row = .{
                .number = @intCast(number),
                .left = 1,
            };
            const at = row.shown(height, true);

            try std.testing.expect(at < height and !seen[at]);
            seen[at] = true;
        }
    }
}

test "a moving GIF: every picture over the one before, cleared and put back as it asks" {
    const allocator = std.testing.allocator;
    const red: [4]u8 = .{ 255, 0, 0, 255 };
    const blue: [4]u8 = .{ 0, 0, 255, 255 };
    const none: [4]u8 = .{ 0, 0, 0, 0 };
    const facts = try Gif.facts_of(samples.moving_gif);

    try std.testing.expectEqual(@as(u32, 3), facts.frames);
    try std.testing.expectEqual(@as(u32, 4), facts.size.width);

    var gif = try Gif.init(allocator, samples.moving_gif);
    defer gif.deinit(allocator);

    const first = (try gif.next()).?;

    try std.testing.expectEqual(@as(u32, 100), first.delay_ms);
    try std.testing.expectEqualSlices(u8, &red, first.pixels[0..4]);
    try std.testing.expectEqualSlices(u8, &red, first.pixels[15 * 4 ..][0..4]);

    const second = (try gif.next()).?;

    try std.testing.expectEqualSlices(u8, &blue, second.pixels[0..4]);
    try std.testing.expectEqualSlices(u8, &red, second.pixels[2 * 4 ..][0..4]);

    const third = (try gif.next()).?;

    try std.testing.expectEqualSlices(u8, &none, third.pixels[0..4]);
    try std.testing.expectEqualSlices(u8, &blue, third.pixels[15 * 4 ..][0..4]);
    try std.testing.expect(try gif.next() == null);
    try std.testing.expectEqual(@as(u32, 0), gif.plays);
}

test "what follows a full picture's pixels is skipped, not decoded, and the next one found" {
    const allocator = std.testing.allocator;
    const red: [4]u8 = .{ 255, 0, 0, 255 };
    const blue: [4]u8 = .{ 0, 0, 255, 255 };
    var gif = try Gif.init(allocator, samples.overfull_gif);
    defer gif.deinit(allocator);

    const first = (try gif.next()).?;

    try std.testing.expectEqualSlices(u8, &red, first.pixels[0..4]);
    _ = (try gif.next()).?;

    const third = (try gif.next()).?;

    try std.testing.expectEqualSlices(u8, &blue, third.pixels[15 * 4 ..][0..4]);
    try std.testing.expect(try gif.next() == null);

    // The same code before the last pixel is an error.
    var wide = samples.overfull_gif[0..samples.overfull_gif.len].*;
    const width_at = std.mem.indexOfScalar(u8, &wide, 0x2c).? + 5;

    try std.testing.expectEqual(@as(u8, 1), wide[width_at]);
    wide[width_at] = 2;

    var refused = try Gif.init(allocator, &wide);
    defer refused.deinit(allocator);

    try std.testing.expectError(error.Decode, refused.next());
}

test "a GIF cut off anywhere is refused or ends early, never read past" {
    const allocator = std.testing.allocator;

    for (0..samples.moving_gif.len) |cut| {
        var gif = Gif.init(allocator, samples.moving_gif[0..cut]) catch |err| {
            try std.testing.expectEqual(error.Decode, err);
            continue;
        };
        defer gif.deinit(allocator);

        while (gif.next() catch |err| refused: {
            try std.testing.expectEqual(error.Decode, err);
            break :refused null;
        }) |frame| {
            try std.testing.expectEqual(@as(usize, 64), frame.pixels.len);
        }
    }
}

test "fuzz: no GIF reads past its bytes" {
    try std.testing.fuzz({}, fuzz_one, .{
        .corpus = &.{samples.moving_gif},
    });
}

fn fuzz_one(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [512]u8 = undefined;
    const bytes = buffer[0..smith.slice(&buffer)];
    const size = Gif.size_of(bytes) orelse return;

    std.debug.assert(bytes.len >= 13);

    if (@as(u64, size.width) * size.height > 1 << 16) {
        return;
    }

    read_all(bytes) catch |err| try std.testing.expectEqual(error.Decode, err);
}

fn read_all(bytes: []const u8) !void {
    var gif = try Gif.init(std.testing.allocator, bytes);
    defer gif.deinit(std.testing.allocator);

    // Every turn is one picture of the bytes there are.
    while (try gif.next()) |frame| {
        std.debug.assert(frame.pixels.len == gif.canvas.len * 4);
    }
}
