//! An icon file: several pictures of one thing, each a PNG or a bitmap without its file
//! header. The largest is the one resized, of equals the one with the most colours.

const std = @import("std");
const image = @import("../image.zig");
const header = @import("header.zig");
const Pixels = @import("pixels.zig");

const Error = image.Error;
const directory_len: u32 = 6;
const entry_len: u32 = 16;
const entries_max: u32 = 256;
const file_header_len: u32 = 14;
const bitmap_header_len: u32 = 40;
const png_magic = "\x89PNG\r\n\x1a\n";

const Best = struct {
    data: []const u8,
    size: image.Size,
    depth: u32,
};

pub fn size_of(bytes: []const u8) ?image.Size {
    const found = best(bytes) orelse return null;

    std.debug.assert(found.size.width > 0 and found.size.height > 0);

    return found.size;
}

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) Error!Pixels {
    const found = best(bytes) orelse return error.Decode;

    std.debug.assert(@as(u64, found.size.width) * found.size.height <= image.pixels_max);

    if (std.mem.startsWith(u8, found.data, png_magic)) {
        return Pixels.decode(found.data, null);
    }

    return bitmap(allocator, found.data, found.size);
}

fn best(bytes: []const u8) ?Best {
    std.debug.assert(bytes.len <= std.math.maxInt(u32));

    if (bytes.len < directory_len) {
        return null;
    }

    const count = @min(std.mem.readInt(u16, bytes[4..6], .little), entries_max);
    var chosen: ?Best = null;

    for (0..count) |index| {
        const at = directory_len + index * entry_len;

        if (at + entry_len > bytes.len) {
            break;
        }

        const found = entry(bytes, bytes[at..][0..entry_len]) orelse continue;
        const kept = chosen orelse {
            chosen = found;
            continue;
        };
        const area = @as(u64, found.size.width) * found.size.height;
        const area_kept = @as(u64, kept.size.width) * kept.size.height;

        if (area > area_kept or (area == area_kept and found.depth > kept.depth)) {
            chosen = found;
        }
    }

    return chosen;
}

fn entry(bytes: []const u8, described: *const [entry_len]u8) ?Best {
    const len: u64 = std.mem.readInt(u32, described[8..12], .little);
    const offset: u64 = std.mem.readInt(u32, described[12..16], .little);

    if (len < bitmap_header_len or offset + len > bytes.len) {
        return null;
    }

    const data = bytes[@intCast(offset)..][0..@intCast(len)];

    std.debug.assert(data.len >= bitmap_header_len);

    if (std.mem.startsWith(u8, data, png_magic)) {
        const size = header.drawn_size(data) orelse return null;

        return .{
            .data = data,
            .size = size,
            .depth = 32,
        };
    }

    const doubled = header.bmp(data) orelse return null;

    // The height counts the picture and the mask under it.
    return if (doubled.height < 2) null else .{
        .data = data,
        .size = .{
            .width = doubled.width,
            .height = doubled.height / 2,
        },
        .depth = std.mem.readInt(u16, data[14..16], .little),
    };
}

/// The bitmap given the file header it lacks, for stb to read; what the mask leaves out is
/// transparent, unless the pixels carry transparency themselves.
fn bitmap(allocator: std.mem.Allocator, data: []const u8, size: image.Size) Error!Pixels {
    std.debug.assert(data.len >= bitmap_header_len);
    std.debug.assert(size.width <= image.side_max and size.height <= image.side_max);

    const depth = std.mem.readInt(u16, data[14..16], .little);
    const colors_used = std.mem.readInt(u32, data[32..36], .little);

    const compression = std.mem.readInt(u32, data[16..20], .little);
    const known = std.mem.readInt(u32, data[0..4], .little) == bitmap_header_len;

    if (!known or compression != 0 or colors_used > 256) {
        return error.Decode;
    }

    const colors: u32 = switch (depth) {
        1, 4, 8 => if (colors_used == 0) @as(u32, 1) << @intCast(depth) else colors_used,
        24, 32 => 0,
        else => return error.Decode,
    };
    const start = bitmap_header_len + colors * 4;
    const end = start + stride_of(size.width, depth) * size.height;

    if (end > data.len) {
        return error.Decode;
    }

    const file = try allocator.alloc(u8, file_header_len + end);
    defer allocator.free(file);

    @memset(file[0..file_header_len], 0);
    @memcpy(file[0..2], "BM");
    std.mem.writeInt(u32, file[10..14], file_header_len + start, .little);
    @memcpy(file[file_header_len..], data[0..end]);
    std.mem.writeInt(u32, file[file_header_len + 8 ..][0..4], size.height, .little);

    var pixels = try Pixels.decode(file, 4);
    errdefer pixels.deinit(allocator);

    if (pixels.width != size.width or pixels.height != size.height) {
        return error.Decode;
    }

    if (depth < 32 or no_alpha(data[start..end])) {
        mask(pixels.decoded.?, data[end..], size);
    }

    return pixels;
}

fn stride_of(width: u32, depth: u32) u32 {
    std.debug.assert(width > 0 and width <= image.side_max);
    std.debug.assert(depth <= 32);

    return (width * depth + 31) / 32 * 4;
}

fn no_alpha(rows: []const u8) bool {
    std.debug.assert(rows.len % 4 == 0);

    var at: usize = 3;

    while (at < rows.len) : (at += 4) {
        if (rows[at] != 0) {
            return false;
        }
    }

    return true;
}

/// One bit for each pixel, bottom row first; a file without its mask has nothing left out.
fn mask(pixels: [*]u8, bits: []const u8, size: image.Size) void {
    const stride = stride_of(size.width, 1);

    std.debug.assert(stride % 4 == 0);

    if (bits.len < @as(usize, stride) * size.height) {
        return;
    }

    for (0..size.height) |row| {
        const line = bits[(size.height - 1 - row) * stride ..][0..stride];

        for (0..size.width) |column| {
            if (line[column / 8] & (@as(u8, 0x80) >> @intCast(column % 8)) != 0) {
                pixels[(row * size.width + column) * 4 + 3] = 0;
            }
        }
    }
}
