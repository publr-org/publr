//! Resizing, cropping and re-encoding images in memory on the vendored C libraries: what a
//! media address with `?w=` asks for. Every image type but SVG, which has no pixels, is read;
//! JPEG, PNG and WebP are written.

const std = @import("std");
const builtin = @import("builtin");

const header = @import("image/header.zig");
const names = @import("image/names.zig");
const animation = @import("image/animation.zig");
const ico = @import("image/ico.zig");
const Gif = @import("image/gif.zig");
const Pixels = @import("image/pixels.zig");
const encode = @import("image/encode.zig");

pub const kind_of = header.kind_of;
pub const mime_type_of = header.mime_type;
pub const kind_bytes = header.kind_bytes;
pub const size_of = header.size_of;
pub const drawn_size = header.drawn_size;
pub const negotiate = names.negotiate;
pub const own_format = names.own_format;
pub const cache_suffix = names.cache_suffix;

// stb takes its memory from here natively, so a large picture gives it back (`memory.zig`).
comptime {
    if (builtin.os.tag != .wasi) {
        _ = @import("image/memory.zig");
    }
}

/// What one image may hold once decoded, so a small file cannot claim gigabytes of pixels.
pub const pixels_max: u64 = 40_000_000;
pub const side_max: u32 = 16_384;
pub const quality_default: u8 = 90;
pub const suffix_len_max: u32 = 64;
/// The browser build writes JPEG and PNG only, and leaves WebP and AVIF files as they are:
/// libwebp would make the module a third larger for copies a page shows once.
pub const webp_written = builtin.os.tag != .wasi;
pub const avif_read = builtin.os.tag != .wasi;

pub const Format = enum {
    jpeg,
    png,
    webp,

    pub fn mime_type(format: Format) []const u8 {
        const name = switch (format) {
            .jpeg => "image/jpeg",
            .png => "image/png",
            .webp => "image/webp",
        };

        std.debug.assert(std.mem.startsWith(u8, name, "image/"));

        return name;
    }

    pub fn extension(format: Format) []const u8 {
        const name = switch (format) {
            .jpeg => ".jpg",
            .png => ".png",
            .webp => ".webp",
        };

        std.debug.assert(name[0] == '.');

        return name;
    }
};

/// With a width and a height: `crop` cuts that many pixels around the focal point at full
/// resolution, `cover` scales the image down until it covers them, then cuts.
pub const Fit = enum { crop, cover };

pub const Params = struct {
    width: ?u32 = null,
    height: ?u32 = null,
    /// Where the subject is, in percent of the width and the height.
    focal_x: u8 = 50,
    focal_y: u8 = 50,
    fit: Fit = .crop,
    /// Null keeps a JPEG or a PNG what it is, and makes any other a PNG when it is
    /// transparent, else a JPEG.
    format: ?Format = null,
    quality: u8 = quality_default,
    /// Whether the file as it is may answer when no copy of it would be smaller.
    or_original: bool = false,
};

pub const Processed = struct {
    bytes: []u8,
    format: Format,
    width: u32,
    height: u32,
};

pub const Size = struct {
    width: u32,
    height: u32,
};

pub const Error = error{ Decode, Unsupported, TooLarge, Resize, Encode, OutOfMemory };

/// Whether files of this type are read, so a smaller one can be made.
pub fn processable(mime_type: []const u8) bool {
    std.debug.assert(mime_type.len <= 255);

    for (std.enums.values(header.Kind)) |kind| {
        if (std.mem.eql(u8, mime_type, header.mime_type(kind))) {
            return readable(kind);
        }
    }

    return false;
}

fn readable(kind: header.Kind) bool {
    std.debug.assert(webp_written or !avif_read);

    return switch (kind) {
        .jpeg, .png, .gif, .bmp, .ico => true,
        .webp => webp_written,
        .avif => avif_read,
    };
}

/// What `/media/<key>?w=` answers of `source`, from `allocator`; null when that is the file
/// as it is: it moves and cannot be made smaller moving, it is one of the types that are
/// not always readable and this one is not, or no copy of it would be smaller.
pub fn copy_of(
    allocator: std.mem.Allocator,
    source: []const u8,
    params: Params,
) Error!?Processed {
    std.debug.assert(params.quality >= 1 and params.quality <= 100);

    const kind = header.kind_of(source) orelse return error.Decode;

    if (kind == .jpeg or kind == .png) {
        return try process(allocator, source, params);
    }

    const made = smaller(allocator, kind, source, params) catch |err| switch (err) {
        error.Decode, error.Unsupported, error.TooLarge => return null,
        else => return err,
    } orelse return null;

    // A cut picture is another picture; one only scaled is there to be smaller.
    const cut = params.width != null and params.height != null;

    if (cut or !original_answers(kind, params) or made.bytes.len < source.len) {
        return made;
    }

    allocator.free(made.bytes);

    return null;
}

fn smaller(
    allocator: std.mem.Allocator,
    kind: header.Kind,
    source: []const u8,
    params: Params,
) Error!?Processed {
    std.debug.assert(kind != .jpeg and kind != .png);

    if (!readable(kind)) {
        return null;
    }

    const size = try header.size_of(source) orelse return error.Decode;
    const moves = try animation.moves(kind, source);
    const after = Pixels.size_after(size, params);
    const same = std.meta.eql(size, after) and params.quality == quality_default;

    if (moves and params.format != .webp) {
        return null;
    }

    // Written again at its own size, a compressed file only loses.
    if (same and original_answers(kind, params) and (kind == .webp or kind == .avif)) {
        return null;
    }

    if (moves) {
        return if (webp_written) try animation.resized(allocator, kind, source, params) else null;
    }

    return try process(allocator, source, params);
}

/// Whether whoever asked can show the file as it is.
fn original_answers(kind: header.Kind, params: Params) bool {
    if (!params.or_original) {
        return false;
    }

    return params.format == .webp or (kind != .webp and kind != .avif);
}

/// Decode, resize or crop as asked (never larger than the source), encode: one picture, an
/// animation's first. The bytes are the caller's, from `allocator`.
pub fn process(allocator: std.mem.Allocator, source: []const u8, params: Params) Error!Processed {
    std.debug.assert(params.quality >= 1 and params.quality <= 100);
    std.debug.assert(params.focal_x <= 100 and params.focal_y <= 100);

    const kind = header.kind_of(source) orelse return error.Decode;
    const size = try header.size_of(source) orelse return error.Decode;
    const pixels_count = @as(u64, size.width) * size.height;

    if (size.width > side_max or size.height > side_max or pixels_count > pixels_max) {
        return error.TooLarge;
    }

    var pixels = try decoded(allocator, kind, source);
    defer pixels.deinit(allocator);

    try pixels.apply(allocator, params);

    const drawn = kind == .jpeg or kind == .png;
    const transparent = if (drawn) pixels.channels == 4 else pixels.transparent();

    // Nothing shows through it, so it needs no lossless copy.
    if (!transparent) {
        pixels.photo = true;
    }

    const format = params.format orelse switch (kind) {
        .jpeg => .jpeg,
        .png => .png,
        else => if (transparent) Format.png else .jpeg,
    };
    const bytes = try encode.encode(allocator, pixels.view(), format, params.quality);

    std.debug.assert(bytes.len > 0);

    return .{
        .bytes = bytes,
        .format = format,
        .width = pixels.width,
        .height = pixels.height,
    };
}

fn decoded(allocator: std.mem.Allocator, kind: header.Kind, source: []const u8) Error!Pixels {
    std.debug.assert(source.len > 0);

    return switch (kind) {
        .jpeg, .png, .bmp => Pixels.decode(source, null),
        .gif => Gif.first(allocator, source),
        .ico => ico.decode(allocator, source),
        .webp => if (webp_written)
            @import("image/webp.zig").decode(allocator, source)
        else
            error.Unsupported,
        .avif => if (avif_read)
            @import("image/avif.zig").decode(allocator, source)
        else
            error.Unsupported,
    };
}

test {
    _ = names;
    _ = @import("image/memory.zig");
    _ = @import("image/tests.zig");

    if (avif_read) {
        _ = @import("image/avif/tests.zig");
    }
}
