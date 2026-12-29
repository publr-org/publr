//! A moving GIF or WebP made smaller: every picture of it, written as a moving WebP.

const std = @import("std");
const image = @import("../image.zig");
const header = @import("header.zig");
const Pixels = @import("pixels.zig");
const Gif = @import("gif.zig");
const webp = @import("webp.zig");

const Error = image.Error;

/// A copy keeps one of the few threads that make them, so what one may cost is held:
/// pictures, the pixels read over all of them, and the pixels written.
pub const frames_max: u32 = 600;
pub const pixels_read_max: u64 = 100_000_000;
pub const pixels_written_max: u64 = 20_000_000;

const Facts = struct {
    size: image.Size,
    frames: u32,
    plays: u32,
};

const Reader = union(enum) {
    gif: Gif,
    webp: webp.Reader,

    fn next(reader: *Reader) Error!?Shown {
        switch (reader.*) {
            inline else => |*each| {
                const frame = try each.next() orelse return null;

                std.debug.assert(frame.pixels.len % 4 == 0);

                return .{
                    .pixels = frame.pixels,
                    .delay_ms = frame.delay_ms,
                };
            },
        }
    }
};

const Shown = struct {
    pixels: []const u8,
    delay_ms: u32,
};

/// Whether the file holds more than one picture shown in turn.
pub fn moves(kind: header.Kind, source: []const u8) Error!bool {
    std.debug.assert(source.len > 0);

    return switch (kind) {
        .gif => (try Gif.facts_of(source)).frames > 1,
        .webp => webp.moves(source),
        else => false,
    };
}

/// The animation at the size asked for; null when that is more work than the limits allow.
pub fn resized(
    allocator: std.mem.Allocator,
    kind: header.Kind,
    source: []const u8,
    params: image.Params,
) Error!?image.Processed {
    std.debug.assert(kind == .gif or kind == .webp);
    std.debug.assert(image.webp_written);

    const facts = try facts_of(kind, source);
    const canvas = @as(u64, facts.size.width) * facts.size.height;

    if (canvas > image.pixels_max) {
        return null;
    }

    if (facts.frames > frames_max or canvas * facts.frames > pixels_read_max) {
        return null;
    }

    const size = Pixels.size_after(facts.size, params);

    if (@as(u64, size.width) * size.height * facts.frames > pixels_written_max) {
        return null;
    }

    var reader: Reader = switch (kind) {
        .gif => .{
            .gif = try Gif.init(allocator, source),
        },
        else => .{
            .webp = try webp.Reader.init(source),
        },
    };
    defer switch (reader) {
        .gif => |*gif| gif.deinit(allocator),
        .webp => |*moving| moving.deinit(),
    };

    return try written(allocator, &reader, facts, size, params);
}

fn written(
    allocator: std.mem.Allocator,
    reader: *Reader,
    facts: Facts,
    size: image.Size,
    params: image.Params,
) Error!image.Processed {
    std.debug.assert(facts.frames > 0 and facts.frames <= frames_max);

    var writer = try webp.Writer.init(size, facts.plays, params.quality);
    defer writer.deinit();

    var frames: u32 = 0;

    while (try reader.next()) |shown| : (frames += 1) {
        if (frames == facts.frames) {
            return error.Decode;
        }

        var pixels: Pixels = .{
            .lent = shown.pixels,
            .width = facts.size.width,
            .height = facts.size.height,
            .channels = 4,
        };
        defer pixels.deinit(allocator);

        try pixels.apply(allocator, params);
        try writer.add(pixels.view(), shown.delay_ms);
    }

    if (frames != facts.frames) {
        return error.Decode;
    }

    return .{
        .bytes = try writer.finish(allocator),
        .format = .webp,
        .width = size.width,
        .height = size.height,
    };
}

fn facts_of(kind: header.Kind, source: []const u8) Error!Facts {
    std.debug.assert(source.len > 0);

    if (kind == .gif) {
        const facts = try Gif.facts_of(source);

        return .{
            .size = facts.size,
            .frames = facts.frames,
            .plays = facts.plays,
        };
    }

    const facts = try webp.Reader.facts_of(source);

    return .{
        .size = facts.size,
        .frames = facts.frames,
        .plays = facts.plays,
    };
}
