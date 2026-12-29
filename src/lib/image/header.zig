//! What an image file is, told by its first bytes, never by its name, and the size it says
//! it has, read without decoding a pixel.

const std = @import("std");
const api = @import("api.zig").api;
const image = @import("../image.zig");
const gif = @import("gif.zig");
const ico = @import("ico.zig");

const Size = image.Size;

pub const Kind = enum { jpeg, png, webp, gif, bmp, ico, avif };

/// So many first bytes tell a type that is written here (`kind_of`).
pub const kind_bytes: u32 = 12;
/// How many brands an AVIF's first box is searched through.
const brands_max: u32 = 64;
const bmp_header_len: u32 = 14;

pub fn kind_of(bytes: []const u8) ?Kind {
    const signatures = [_]struct {
        kind: Kind,
        magic: []const u8,
    }{
        .{
            .kind = .jpeg,
            .magic = "\xff\xd8\xff",
        },
        .{
            .kind = .png,
            .magic = "\x89PNG\r\n\x1a\n",
        },
        .{
            .kind = .gif,
            .magic = "GIF8",
        },
        .{
            .kind = .bmp,
            .magic = "BM",
        },
        .{
            .kind = .ico,
            .magic = "\x00\x00\x01\x00",
        },
    };

    for (signatures) |signature| {
        std.debug.assert(signature.magic.len >= 2);

        if (std.mem.startsWith(u8, bytes, signature.magic)) {
            return signature.kind;
        }
    }

    const riff = bytes.len >= 12 and std.mem.startsWith(u8, bytes, "RIFF");

    if (riff and std.mem.eql(u8, bytes[8..12], "WEBP")) {
        return .webp;
    }

    return if (avif_brand(bytes)) .avif else null;
}

/// The type a browser is told, of what the bytes are.
pub fn mime_type(kind: Kind) []const u8 {
    const name = switch (kind) {
        .jpeg => "image/jpeg",
        .png => "image/png",
        .webp => "image/webp",
        .gif => "image/gif",
        .bmp => "image/bmp",
        .ico => "image/x-icon",
        .avif => "image/avif",
    };

    std.debug.assert(std.mem.startsWith(u8, name, "image/"));

    return name;
}

/// The size the file says it has; null for what is no image, or says none.
pub fn size_of(bytes: []const u8) error{OutOfMemory}!?Size {
    std.debug.assert(bytes.len <= std.math.maxInt(c_int));

    const kind = kind_of(bytes) orelse return null;
    const size = switch (kind) {
        .jpeg, .png => drawn_size(bytes),
        .webp => webp(bytes),
        .gif => gif.size_of(bytes),
        .bmp => bmp(bytes[@min(bytes.len, bmp_header_len)..]),
        .ico => ico.size_of(bytes),
        .avif => if (image.avif_read) try @import("avif.zig").size_of(bytes) else null,
    } orelse return null;

    return if (size.width == 0 or size.height == 0) null else size;
}

/// A JPEG's or a PNG's.
pub fn drawn_size(bytes: []const u8) ?Size {
    std.debug.assert(bytes.len > 0);

    var width: c_int = 0;
    var height: c_int = 0;
    var channels: c_int = 0;
    const length: c_int = @intCast(bytes.len);

    if (api.stbi_info_from_memory(bytes.ptr, length, &width, &height, &channels) == 0) {
        return null;
    }

    std.debug.assert(width > 0 and height > 0);

    return .{
        .width = @intCast(width),
        .height = @intCast(height),
    };
}

/// The three first chunks a WebP may open with: a photo's, a lossless one's, an extended
/// one's with the canvas of an animation.
fn webp(bytes: []const u8) ?Size {
    std.debug.assert(std.mem.startsWith(u8, bytes, "RIFF"));

    if (bytes.len < 30) {
        return null;
    }

    const chunk = bytes[12..16];
    const data = bytes[20..30];

    if (std.mem.eql(u8, chunk, "VP8X")) {
        return .{
            .width = @as(u32, std.mem.readInt(u24, data[4..7], .little)) + 1,
            .height = @as(u32, std.mem.readInt(u24, data[7..10], .little)) + 1,
        };
    }

    if (std.mem.eql(u8, chunk, "VP8L")) {
        const packed_sides = std.mem.readInt(u32, data[1..5], .little);

        return if (data[0] != 0x2f) null else .{
            .width = (packed_sides & 0x3fff) + 1,
            .height = ((packed_sides >> 14) & 0x3fff) + 1,
        };
    }

    if (!std.mem.eql(u8, chunk, "VP8 ") or !std.mem.eql(u8, data[3..6], "\x9d\x01\x2a")) {
        return null;
    }

    return .{
        .width = std.mem.readInt(u16, data[6..8], .little) & 0x3fff,
        .height = std.mem.readInt(u16, data[8..10], .little) & 0x3fff,
    };
}

/// A bitmap's own header, which an icon carries without the file header before it.
pub fn bmp(header: []const u8) ?Size {
    std.debug.assert(header.len <= std.math.maxInt(u32));

    if (header.len < 12) {
        return null;
    }

    const header_len = std.mem.readInt(u32, header[0..4], .little);

    if (header_len == 12) {
        return .{
            .width = std.mem.readInt(u16, header[4..6], .little),
            .height = std.mem.readInt(u16, header[6..8], .little),
        };
    }

    const width = std.mem.readInt(i32, header[4..8], .little);
    const height = std.mem.readInt(i32, header[8..12], .little);

    // A negative height is a bitmap kept from its top row down.
    return if (header_len < 40 or width <= 0) null else .{
        .width = @intCast(width),
        .height = @abs(height),
    };
}

fn avif_brand(bytes: []const u8) bool {
    if (bytes.len < 16 or !std.mem.eql(u8, bytes[4..8], "ftyp")) {
        return false;
    }

    const box_len = std.mem.readInt(u32, bytes[0..4], .big);
    const box = bytes[8..@max(8, @min(bytes.len, box_len, 8 + brands_max * 4))];
    var brands = std.mem.window(u8, box, 4, 4);

    std.debug.assert(box.len <= brands_max * 4);

    while (brands.next()) |brand| {
        if (std.mem.eql(u8, brand, "avif") or std.mem.eql(u8, brand, "avis")) {
            return true;
        }
    }

    return false;
}

test "kind_of: by the first bytes, nothing else" {
    try std.testing.expectEqual(Kind.jpeg, kind_of("\xff\xd8\xff\xe0").?);
    try std.testing.expectEqual(Kind.gif, kind_of("GIF89a").?);
    try std.testing.expectEqual(Kind.webp, kind_of("RIFF\x00\x00\x00\x00WEBPVP8 ").?);
    const listed = "\x00\x00\x00\x18ftypmif1\x00\x00\x00\x00avif";

    try std.testing.expectEqual(Kind.avif, kind_of(listed).?);
    try std.testing.expect(kind_of("\x00\x00\x00\x18ftypisom\x00\x00\x00\x00mp42") == null);
    try std.testing.expect(kind_of("RIFF\x00\x00\x00\x00WAVE") == null);
    try std.testing.expect(kind_of("<svg></svg>") == null);
    try std.testing.expect(kind_of("") == null);
}

test "size_of: from the header alone, null when it is cut off or says nothing" {
    const extended = "RIFF\x00\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x10\x00\x00\x00" ++
        "\x2b\x01\x00\xc7\x00\x00";
    const upside_down = "BM" ++ @as([12]u8, @splat(0)) ++
        "\x28\x00\x00\x00\x40\x00\x00\x00\xe0\xff\xff\xff";

    try std.testing.expectEqual(Size{
        .width = 300,
        .height = 200,
    }, (try size_of(extended)).?);
    try std.testing.expectEqual(Size{
        .width = 64,
        .height = 32,
    }, (try size_of(upside_down)).?);

    for ([_][]const u8{ extended, upside_down }) |whole| {
        for (0..whole.len - 1) |cut| {
            try std.testing.expect(try size_of(whole[0..cut]) == null);
        }
    }

    const unknown = "RIFF\x00\x00\x00\x00WEBPJUNK" ++ @as([20]u8, @splat(0));

    try std.testing.expect(try size_of(unknown) == null);
}
