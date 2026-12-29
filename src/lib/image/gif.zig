//! A GIF's pictures one after another, each drawn over what the one before left, as a
//! browser shows them: RGBA, never more than the canvas and one copy of it in memory.

const std = @import("std");
const image = @import("../image.zig");
const lzw = @import("gif/lzw.zig");
const Pixels = @import("pixels.zig");

const Gif = @This();
const Error = image.Error;
const screen_len: u32 = 13;
const transparent: u32 = 0;

bytes: []const u8,
at: u32,
width: u32,
height: u32,
/// RGB triples; empty when each picture brings its own.
colors: []const u8,
plays: u32,
canvas: []u32,
/// The canvas before a picture that asks for it back.
before: []u32,
last: Picture = .{},

/// What the blocks before a picture's pixels say.
const Picture = struct {
    left: u32 = 0,
    top: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    interlaced: bool = false,
    colors: []const u8 = "",
    disposal: Disposal = .keep,
    transparent_index: ?u8 = null,
    delay_ms: u32 = 0,
};

const Disposal = enum { keep, clear, restore };

pub const Frame = struct {
    pixels: []const u8,
    delay_ms: u32,
};

pub const Facts = struct {
    size: image.Size,
    frames: u32,
    /// How often it plays; 0 for ever.
    plays: u32,
};

pub fn size_of(bytes: []const u8) ?image.Size {
    std.debug.assert(bytes.len <= std.math.maxInt(u32));

    return if (bytes.len < screen_len) null else .{
        .width = std.mem.readInt(u16, bytes[6..8], .little),
        .height = std.mem.readInt(u16, bytes[8..10], .little),
    };
}

/// Its size and how many pictures it has, counted without decoding one.
pub fn facts_of(bytes: []const u8) Error!Facts {
    var walk = try opened(bytes);
    var frames: u32 = 0;

    while (try walk.picture()) |_| {
        // Every picture takes at least its descriptor's ten bytes.
        std.debug.assert(frames < bytes.len / 10);

        frames += 1;
        _ = try walk.take(1);
        try walk.skip_blocks();
    }

    return .{
        .size = .{
            .width = walk.width,
            .height = walk.height,
        },
        .frames = frames,
        .plays = walk.plays,
    };
}

pub fn init(allocator: std.mem.Allocator, bytes: []const u8) Error!Gif {
    var gif = try opened(bytes);
    const len = @as(u64, gif.width) * gif.height;

    std.debug.assert(len > 0);
    std.debug.assert(len <= image.pixels_max);

    gif.canvas = try allocator.alloc(u32, @intCast(len));
    errdefer allocator.free(gif.canvas);

    gif.before = try allocator.alloc(u32, @intCast(len));

    @memset(gif.canvas, transparent);
    @memset(gif.before, transparent);

    return gif;
}

pub fn deinit(gif: *Gif, allocator: std.mem.Allocator) void {
    std.debug.assert(gif.canvas.len > 0);
    std.debug.assert(gif.canvas.len == gif.before.len);

    allocator.free(gif.canvas);
    allocator.free(gif.before);
    gif.* = undefined;
}

/// The first picture, pixels of the caller's own from `allocator`.
pub fn first(allocator: std.mem.Allocator, bytes: []const u8) Error!Pixels {
    var gif = try init(allocator, bytes);
    defer gif.deinit(allocator);

    const shown = try gif.next() orelse return error.Decode;

    std.debug.assert(shown.pixels.len == @as(usize, gif.width) * gif.height * 4);

    return .{
        .owned = try allocator.dupe(u8, shown.pixels),
        .width = gif.width,
        .height = gif.height,
        .channels = 4,
    };
}

/// The next picture as it is shown, RGBA, the reader's own until the call after; null
/// after the last.
pub fn next(gif: *Gif) Error!?Frame {
    std.debug.assert(gif.canvas.len == @as(usize, gif.width) * gif.height);

    const shown = try gif.picture() orelse return null;

    switch (gif.last.disposal) {
        .keep => {},
        .clear => gif.clear(gif.last),
        .restore => @memcpy(gif.canvas, gif.before),
    }

    if (shown.disposal == .restore) {
        @memcpy(gif.before, gif.canvas);
    }

    try gif.draw(shown);
    gif.last = shown;

    return .{
        .pixels = std.mem.sliceAsBytes(gif.canvas),
        .delay_ms = shown.delay_ms,
    };
}

fn opened(bytes: []const u8) Error!Gif {
    if (bytes.len < screen_len or !std.mem.startsWith(u8, bytes, "GIF8")) {
        return error.Decode;
    }

    const size = size_of(bytes).?;

    if (size.width == 0 or size.height == 0) {
        return error.Decode;
    }

    var gif: Gif = .{
        .bytes = bytes,
        .at = screen_len,
        .width = size.width,
        .height = size.height,
        .colors = "",
        .plays = 1,
        .canvas = &.{},
        .before = &.{},
    };

    gif.colors = try gif.color_table(bytes[10]);

    std.debug.assert(gif.at >= screen_len);

    return gif;
}

/// The colours a flags byte says follow here.
fn color_table(gif: *Gif, flags: u8) Error![]const u8 {
    if (flags & 0x80 == 0) {
        return "";
    }

    const count = @as(u32, 2) << @intCast(flags & 7);

    std.debug.assert(count >= 2 and count <= 256);

    return gif.take(count * 3);
}

fn take(gif: *Gif, len: u32) Error![]const u8 {
    std.debug.assert(gif.at <= gif.bytes.len);

    if (len > gif.bytes.len - gif.at) {
        return error.Decode;
    }

    defer gif.at += len;

    return gif.bytes[gif.at..][0..len];
}

/// Reads up to the next picture's pixels; null at the end, which some files leave unsaid.
fn picture(gif: *Gif) Error!?Picture {
    std.debug.assert(gif.at >= screen_len);

    var found: Picture = .{};

    // Every turn takes a byte or more.
    while (gif.at < gif.bytes.len) {
        switch ((try gif.take(1))[0]) {
            0x21 => try gif.extension(&found),
            0x2c => {
                try gif.describe(&found);

                return found;
            },
            0x3b => return null,
            else => return error.Decode,
        }
    }

    return null;
}

fn describe(gif: *Gif, found: *Picture) Error!void {
    const words = try gif.take(9);

    found.left = std.mem.readInt(u16, words[0..2], .little);
    found.top = std.mem.readInt(u16, words[2..4], .little);
    found.width = std.mem.readInt(u16, words[4..6], .little);
    found.height = std.mem.readInt(u16, words[6..8], .little);
    found.interlaced = words[8] & 0x40 != 0;

    if (found.left + found.width > gif.width or found.top + found.height > gif.height) {
        return error.Decode;
    }

    const own = try gif.color_table(words[8]);

    found.colors = if (own.len > 0) own else gif.colors;

    if (found.colors.len == 0) {
        return error.Decode;
    }

    std.debug.assert(found.colors.len % 3 == 0);
}

fn extension(gif: *Gif, found: *Picture) Error!void {
    const label = (try gif.take(1))[0];
    const said = try gif.take((try gif.take(1))[0]);

    std.debug.assert(said.len <= 255);

    if (label == 0xf9 and said.len >= 4) {
        const hundredths = std.mem.readInt(u16, said[1..3], .little);

        found.delay_ms = @as(u32, hundredths) * 10;
        found.transparent_index = if (said[0] & 1 != 0) said[3] else null;
        found.disposal = switch ((said[0] >> 2) & 7) {
            2 => .clear,
            3 => .restore,
            else => .keep,
        };
    }

    if (label == 0xff and std.mem.eql(u8, said, "NETSCAPE2.0")) {
        const rest = gif.bytes[gif.at..];

        // How often it plays again after the first time, 0 for ever.
        if (rest.len >= 4 and rest[0] == 3 and rest[1] == 1) {
            const again = std.mem.readInt(u16, rest[2..4], .little);

            gif.plays = if (again == 0) 0 else @as(u32, again) + 1;
        }
    }

    if (said.len > 0) {
        try gif.skip_blocks();
    }
}

fn skip_blocks(gif: *Gif) Error!void {
    std.debug.assert(gif.at >= screen_len);

    // Every turn takes a byte or more.
    while (true) {
        const len = (try gif.take(1))[0];

        if (len == 0) {
            return;
        }

        _ = try gif.take(len);
    }
}

fn clear(gif: *Gif, area: Picture) void {
    std.debug.assert(area.left + area.width <= gif.width);
    std.debug.assert(area.top + area.height <= gif.height);

    for (area.top..area.top + area.height) |row| {
        @memset(gif.canvas[row * gif.width + area.left ..][0..area.width], transparent);
    }
}

fn draw(gif: *Gif, shown: Picture) Error!void {
    std.debug.assert(shown.colors.len >= 6 and shown.colors.len <= 256 * 3);

    var palette: [256]u32 = @splat(@bitCast([4]u8{ 0, 0, 0, 255 }));

    for (palette[0 .. shown.colors.len / 3], 0..) |*color, index| {
        const triple = shown.colors[index * 3 ..][0..3];

        color.* = @bitCast([4]u8{ triple[0], triple[1], triple[2], 255 });
    }

    const code_bits = (try gif.take(1))[0];
    var stream = try lzw.Stream.init(gif.bytes[gif.at..], code_bits);
    var row: Row = .{
        .left = shown.width,
    };

    const rows = if (shown.width > 0) shown.height else 0;

    // Every turn is one string of pixels of at least one, or the end.
    while (row.number < rows) {
        const indexes = try stream.next() orelse break;

        for (indexes) |index| {
            if (row.number == rows) {
                break;
            }

            const row_at = shown.top + row.shown(shown.height, shown.interlaced);
            const column_at = shown.left + shown.width - row.left;

            if (shown.transparent_index == null or shown.transparent_index.? != index) {
                gif.canvas[@as(usize, row_at) * gif.width + column_at] = palette[index];
            }

            row.left -= 1;

            if (row.left == 0) {
                row.left = shown.width;
                row.number += 1;
            }
        }
    }

    // What a full picture still has is skipped, never decoded: it may be any length.
    try stream.finish();
    gif.at += @intCast(stream.taken);

    std.debug.assert(gif.at <= gif.bytes.len);
}

pub const Row = struct {
    /// Which of the rows in the file.
    number: u32 = 0,
    /// Pixels of it still to come.
    left: u32,

    /// Where the row goes: an interlaced picture's come every 8th, then those between.
    pub fn shown(row: Row, height: u32, interlaced: bool) u32 {
        std.debug.assert(row.number < height);

        if (!interlaced) {
            return row.number;
        }

        const passes = [_][2]u32{ .{ 0, 8 }, .{ 4, 8 }, .{ 2, 4 }, .{ 1, 2 } };
        var number = row.number;

        for (passes) |pass| {
            const rows = (height -| pass[0] + pass[1] - 1) / pass[1];

            if (number < rows) {
                return pass[0] + number * pass[1];
            }

            number -= rows;
        }

        unreachable;
    }
};

test {
    _ = @import("gif/tests.zig");
}
