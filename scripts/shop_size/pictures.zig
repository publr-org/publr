//! The image files the products name: product shots in lapkop's sizes and formats, drawn as
//! a light background with a few shapes and some grain, and encoded by Publr's own image
//! library (stb and libwebp), so their bytes are what a camera or an old store serves.
const std = @import("std");
const image = @import("image");
const catalog = @import("catalog.zig");
const shape = @import("shape.zig");

const Allocator = std.mem.Allocator;

pub fn write(
    io: std.Io,
    gpa: Allocator,
    random: std.Random,
    media: std.Io.Dir,
    files: []const catalog.File,
) !u64 {
    std.debug.assert(files.len > 0);
    std.debug.assert(catalog.media_folder.len > 0);

    var bytes_total: u64 = 0;

    try media.createDirPath(io, catalog.media_folder);

    for (files) |file| {
        const encoded = try picture(gpa, random, file);
        defer gpa.free(encoded);

        try media.writeFile(io, .{
            .sub_path = file.path,
            .data = encoded,
        });
        bytes_total += encoded.len;
    }

    std.debug.assert(bytes_total > 0);

    return bytes_total;
}

fn picture(gpa: Allocator, random: std.Random, file: catalog.File) ![]u8 {
    std.debug.assert(file.path.len > 0);

    const width = file.frame.width;
    const height = file.frame.height;
    const used = try gpa.alloc(u8, @as(usize, width) * height * 3);
    defer gpa.free(used);

    std.debug.assert(used.len > 0);

    draw(random, used, width, height, grain_of(random, file));

    const stored = try stored_png(gpa, used, width, height);
    defer gpa.free(stored);

    const format: image.Format = switch (file.format) {
        .jpeg, .jpg => .jpeg,
        .webp => .webp,
        .png, .png_named_jpg => .png,
    };
    const processed = try image.process(gpa, stored, .{
        .format = format,
        .quality = 85,
    });

    return processed.bytes;
}

/// A light background with two to five boxes in other colours, and grain over it all.
/// How grainy a picture is, which decides its size: a camera-sized JPEG is a photo (several
/// MiB), a camera-sized PNG a screenshot or a render (smooth); the rest vary.
fn grain_of(random: std.Random, file: catalog.File) u32 {
    std.debug.assert(file.frame.width > 0);

    const camera_sized = file.frame.width >= shape.big_frames[2].width;
    const grain: u32 = if (!camera_sized)
        random.uintLessThan(u32, 40)
    else if (file.format == .png)
        1
    else
        36;

    std.debug.assert(grain < 40);

    return grain;
}

fn draw(random: std.Random, pixels: []u8, width: u32, height: u32, grain: u32) void {
    std.debug.assert(pixels.len == @as(usize, width) * height * 3);
    std.debug.assert(width > 16 and height > 16);

    const base: u8 = 200 + @as(u8, @intCast(random.uintLessThan(u32, 50)));

    for (0..height) |row| {
        for (0..width) |column| {
            const at = (row * width + column) * 3;
            const shade: u8 = @intCast((row * 40) / height);

            for (0..3) |channel| {
                pixels[at + channel] = base - shade;
            }
        }
    }

    const boxes = 2 + random.uintLessThan(u32, 4);

    for (0..boxes) |_| {
        box(random, pixels, width, height);
    }

    if (grain > 0) {
        for (pixels) |*byte| {
            const noise: i32 = @as(i32, @intCast(random.uintLessThan(u32, grain * 2))) -
                @as(i32, @intCast(grain));

            byte.* = @intCast(std.math.clamp(@as(i32, byte.*) + noise, 0, 255));
        }
    }
}

fn box(random: std.Random, pixels: []u8, width: u32, height: u32) void {
    std.debug.assert(width > 16 and height > 16);

    const left = random.uintLessThan(u32, width - 8);
    const top = random.uintLessThan(u32, height - 8);
    const right = left + 8 + random.uintLessThan(u32, width - left - 8 + 1);
    const bottom = top + 8 + random.uintLessThan(u32, height - top - 8 + 1);
    var colour: [3]u8 = undefined;

    random.bytes(&colour);

    std.debug.assert(right <= width and bottom <= height);

    for (top..bottom) |row| {
        for (left..right) |column| {
            const at = (row * width + column) * 3;

            @memcpy(pixels[at .. at + 3], &colour);
        }
    }
}

/// A PNG whose pixels are stored, not compressed: what `image.process` reads and encodes.
fn stored_png(gpa: Allocator, pixels: []const u8, width: u32, height: u32) ![]u8 {
    std.debug.assert(pixels.len == @as(usize, width) * height * 3);
    std.debug.assert(width > 0 and height > 0);

    const row_bytes = width * 3 + 1;
    const raw_len: u32 = row_bytes * height;
    const blocks = (raw_len + 65_534) / 65_535;
    const zlib_len = 2 + blocks * 5 + raw_len + 4;
    var out: std.Io.Writer.Allocating = try .initCapacity(gpa, zlib_len + 64);
    errdefer out.deinit();
    const writer = &out.writer;

    try writer.writeAll("\x89PNG\r\n\x1a\n");

    var header: [13]u8 = undefined;

    std.mem.writeInt(u32, header[0..4], width, .big);
    std.mem.writeInt(u32, header[4..8], height, .big);
    header[8..13].* = .{ 8, 2, 0, 0, 0 };

    try chunk(writer, "IHDR", &header);
    try idat(writer, pixels, width, height, zlib_len);
    try chunk(writer, "IEND", "");

    return out.toOwnedSlice();
}

fn idat(writer: *std.Io.Writer, pixels: []const u8, width: u32, height: u32, len: u32) !void {
    std.debug.assert(len > 6);
    std.debug.assert(pixels.len == @as(usize, width) * height * 3);

    const start = writer.end;
    var adler: std.hash.Adler32 = .{};
    var block_left: u32 = 0;
    var raw_left: u32 = (width * 3 + 1) * height;

    try writer.writeInt(u32, len, .big);
    try writer.writeAll("IDAT\x78\x01");

    for (0..height) |row| {
        const line = pixels[row * width * 3 ..][0 .. width * 3];

        try stored_bytes(writer, &adler, &block_left, &raw_left, &.{0});
        try stored_bytes(writer, &adler, &block_left, &raw_left, line);
    }

    try writer.writeInt(u32, adler.adler, .big);

    const crc = std.hash.Crc32.hash(writer.buffered()[start + 4 ..]);

    try writer.writeInt(u32, crc, .big);

    std.debug.assert(writer.end - start == len + 12);
}

/// Bytes into deflate's stored blocks, opening a block whenever the last one is full.
fn stored_bytes(
    writer: *std.Io.Writer,
    adler: *std.hash.Adler32,
    block_left: *u32,
    raw_left: *u32,
    bytes: []const u8,
) !void {
    std.debug.assert(bytes.len <= raw_left.*);

    var rest = bytes;

    adler.update(bytes);

    while (rest.len > 0) {
        if (block_left.* == 0) {
            const size: u16 = @intCast(@min(raw_left.*, 65_535));
            const last: u8 = if (size == raw_left.*) 1 else 0;

            try writer.writeByte(last);
            try writer.writeInt(u16, size, .little);
            try writer.writeInt(u16, ~size, .little);
            block_left.* = size;
        }

        const taken = @min(rest.len, block_left.*);

        try writer.writeAll(rest[0..taken]);
        rest = rest[taken..];
        block_left.* -= @intCast(taken);
        raw_left.* -= @intCast(taken);
    }

    std.debug.assert(rest.len == 0);
}

fn chunk(writer: *std.Io.Writer, kind: *const [4]u8, data: []const u8) !void {
    std.debug.assert(data.len < 1 << 31);

    var crc: std.hash.Crc32 = .init();

    crc.update(kind);
    crc.update(data);

    try writer.writeInt(u32, @intCast(data.len), .big);
    try writer.writeAll(kind);
    try writer.writeAll(data);
    try writer.writeInt(u32, crc.final(), .big);
}

test "a stored PNG is read back at its size" {
    var prng = std.Random.DefaultPrng.init(5);
    const random = prng.random();
    var pixels: [40 * 30 * 3]u8 = undefined;

    draw(random, &pixels, 40, 30, 10);

    const stored = try stored_png(std.testing.allocator, &pixels, 40, 30);
    defer std.testing.allocator.free(stored);
    const size = try image.size_of(stored) orelse return error.TestUnexpectedResult;

    try std.testing.expectEqual(@as(u32, 40), size.width);
    try std.testing.expectEqual(@as(u32, 30), size.height);
}
