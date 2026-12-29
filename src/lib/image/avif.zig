//! AVIF read through libavif and dav1d: one picture, turned as the file says. A moving one,
//! one with a cut of its own or in high dynamic range goes out as it is.

const std = @import("std");
const api = @import("api.zig").api;
const image = @import("../image.zig");
const Pixels = @import("pixels.zig");
const work = @import("avif/work.zig");

const Error = image.Error;

comptime {
    @export(&work.opened, .{
        .name = "publr_dav1d_open",
    });
}

/// AV1 takes far longer to read than the other formats, and a copy keeps one of the few
/// threads that make them.
pub const pixels_max: u32 = 24_000_000;

/// Null for a file that does not read.
pub fn size_of(source: []const u8) error{OutOfMemory}!?image.Size {
    std.debug.assert(source.len > 0);

    const decoder = opened(source) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else null;
    };
    defer api.avifDecoderDestroy(decoder);

    const found = decoder.*.image.*;

    return if (on_its_side(&found)) .{
        .width = found.height,
        .height = found.width,
    } else .{
        .width = found.width,
        .height = found.height,
    };
}

pub fn decode(allocator: std.mem.Allocator, source: []const u8) Error!Pixels {
    std.debug.assert(source.len > 0);

    const decoder = try opened(source);
    defer api.avifDecoderDestroy(decoder);

    const header = decoder.*.image.*;

    if (@as(u64, header.width) * header.height > pixels_max) {
        return error.TooLarge;
    }

    const light = header.transferCharacteristics;
    const bright = light == api.AVIF_TRANSFER_CHARACTERISTICS_PQ or
        light == api.AVIF_TRANSFER_CHARACTERISTICS_HLG;

    const cut = header.transformFlags & api.AVIF_TRANSFORM_CLAP != 0;

    if (decoder.*.imageCount != 1 or bright or cut) {
        return error.Unsupported;
    }

    work.allow(@as(u64, header.width) * header.height);
    try checked(api.avifDecoderNextImage(decoder));

    return converted(allocator, decoder.*.image);
}

fn opened(source: []const u8) Error!*api.avifDecoder {
    std.debug.assert(source.len > 0);

    const decoder = api.avifDecoderCreate() orelse return error.OutOfMemory;
    errdefer api.avifDecoderDestroy(decoder);

    decoder.*.maxThreads = 1;
    decoder.*.ignoreExif = 1;
    decoder.*.ignoreXMP = 1;
    decoder.*.imageSizeLimit = @intCast(image.pixels_max);
    decoder.*.imageDimensionLimit = image.side_max;
    decoder.*.imageCountLimit = 1 << 10;
    decoder.*.strictFlags = api.AVIF_STRICT_DISABLED;

    try checked(api.avifDecoderSetIOMemory(decoder, source.ptr, source.len));
    try checked(api.avifDecoderParse(decoder));

    if (decoder.*.image.*.width == 0 or decoder.*.image.*.height == 0) {
        return error.Decode;
    }

    return decoder;
}

fn checked(result: api.avifResult) Error!void {
    if (result == api.AVIF_RESULT_OK) {
        return;
    }

    return if (result == api.AVIF_RESULT_OUT_OF_MEMORY) error.OutOfMemory else error.Decode;
}

fn converted(allocator: std.mem.Allocator, found: *const api.avifImage) Error!Pixels {
    std.debug.assert(found.width > 0 and found.height > 0);

    const channels: u32 = if (found.alphaPlane != null) 4 else 3;
    const len = @as(usize, found.width) * found.height * channels;
    var pixels: Pixels = .{
        .owned = try allocator.alloc(u8, len),
        .width = found.width,
        .height = found.height,
        .channels = channels,
        .photo = true,
    };
    errdefer pixels.deinit(allocator);

    var into: api.avifRGBImage = undefined;

    api.avifRGBImageSetDefaults(&into, found);
    into.depth = 8;
    into.format = if (channels == 4) api.AVIF_RGB_FORMAT_RGBA else api.AVIF_RGB_FORMAT_RGB;
    into.pixels = pixels.owned.?.ptr;
    into.rowBytes = found.width * channels;
    into.maxThreads = 1;

    try checked(api.avifImageYUVToRGB(found, &into));
    try turned(allocator, &pixels, found);

    return pixels;
}

fn on_its_side(found: *const api.avifImage) bool {
    const turns = found.transformFlags & api.AVIF_TRANSFORM_IROT != 0;

    std.debug.assert(found.irot.angle <= 3);

    return turns and found.irot.angle % 2 == 1;
}

/// The pixels as the file says they are shown: quarter turns against the clock, then
/// mirrored top to bottom or left to right.
fn turned(allocator: std.mem.Allocator, pixels: *Pixels, found: *const api.avifImage) Error!void {
    const turns = found.transformFlags & api.AVIF_TRANSFORM_IROT != 0;
    const mirrors = found.transformFlags & api.AVIF_TRANSFORM_IMIR != 0;
    const angle: u32 = if (turns) found.irot.angle else 0;

    if (angle == 0 and !mirrors) {
        return;
    }

    std.debug.assert(angle <= 3);
    std.debug.assert(found.imir.axis <= 1);

    const from = pixels.view();
    const sideways = angle % 2 == 1;
    const width = if (sideways) from.height else from.width;
    const height = if (sideways) from.width else from.height;
    const channels = from.channels;
    const out = try allocator.alloc(u8, from.bytes.len);

    for (0..height) |shown_row| {
        const row = if (mirrors and found.imir.axis == 0) height - 1 - shown_row else shown_row;

        for (0..width) |shown_column| {
            const mirrored = mirrors and found.imir.axis == 1;
            const column = if (mirrored) width - 1 - shown_column else shown_column;
            const from_row, const from_column = switch (angle) {
                0 => .{ row, column },
                1 => .{ column, from.width - 1 - row },
                2 => .{ from.height - 1 - row, from.width - 1 - column },
                else => .{ from.height - 1 - column, row },
            };
            const at = (from_row * from.width + from_column) * channels;
            const to = (shown_row * width + shown_column) * channels;

            @memcpy(out[to..][0..channels], from.bytes[at..][0..channels]);
        }
    }

    pixels.replace(allocator, out, width, height);
}
