//! A decoded image: RGB, or RGBA when the source has transparency, cropped and resized in
//! place of itself.

const std = @import("std");
const api = @import("api.zig").api;
const image = @import("../image.zig");

const Pixels = @This();

/// What stb decoded, freed with `stbi_image_free`.
decoded: ?[*]u8 = null,
/// Another's pixels, only read: one picture of an animation.
lent: []const u8 = "",
/// The allocator's own, in place of either: decoded into, or made by a crop or a resize.
owned: ?[]u8 = null,
width: u32,
height: u32,
channels: u32,
/// From a file that keeps photographs: written again as one, transparent or not.
photo: bool = false,

pub const View = struct {
    bytes: []const u8,
    width: u32,
    height: u32,
    channels: u32,
    photo: bool = false,
};

/// A JPEG, PNG or BMP through stb, in `channels` or as many as it has.
pub fn decode(source: []const u8, channels: ?u32) image.Error!Pixels {
    std.debug.assert(source.len > 0);
    std.debug.assert(source.len <= std.math.maxInt(c_int));

    var width: c_int = 0;
    var height: c_int = 0;
    var found: c_int = 0;
    const length: c_int = @intCast(source.len);

    if (api.stbi_info_from_memory(source.ptr, length, &width, &height, &found) == 0) {
        return error.Decode;
    }

    // Grey and grey-alpha are widened, so every buffer is RGB or RGBA.
    const wanted: c_int = if (channels) |given| @intCast(given) else widened: {
        break :widened if (@mod(found, 2) == 0) 4 else 3;
    };
    const decoded = api.stbi_load_from_memory(source.ptr, length, &width, &height, &found, wanted);
    const pixels = decoded orelse return failed();

    std.debug.assert(width > 0 and height > 0);

    return .{
        .decoded = pixels,
        .width = @intCast(width),
        .height = @intCast(height),
        .channels = @intCast(wanted),
    };
}

/// Why stb could not decode: out of memory is said as it is, never as a picture it cannot
/// read.
fn failed() image.Error {
    const reason = api.stbi_failure_reason() orelse return error.Decode;
    const text = std.mem.span(reason);

    std.debug.assert(text.len < 64);

    if (std.mem.eql(u8, text, "outofmem")) {
        return error.OutOfMemory;
    }

    std.debug.assert(text.len > 0);

    return error.Decode;
}

pub fn deinit(pixels: *Pixels, allocator: std.mem.Allocator) void {
    std.debug.assert(pixels.channels == 3 or pixels.channels == 4);

    if (pixels.owned) |owned| {
        allocator.free(owned);
    }

    if (pixels.decoded) |decoded| {
        api.stbi_image_free(decoded);
    }

    pixels.* = undefined;
}

pub fn view(pixels: *const Pixels) View {
    const len = @as(usize, pixels.width) * pixels.height * pixels.channels;

    std.debug.assert(len > 0);

    const given = if (pixels.decoded) |decoded| decoded[0..len] else pixels.lent;
    const bytes = pixels.owned orelse given;

    std.debug.assert(bytes.len == len);

    return .{
        .bytes = bytes,
        .width = pixels.width,
        .height = pixels.height,
        .channels = pixels.channels,
        .photo = pixels.photo,
    };
}

/// Whether any pixel lets what is behind it through.
pub fn transparent(pixels: *const Pixels) bool {
    const bytes = pixels.view().bytes;

    std.debug.assert(bytes.len > 0);

    if (pixels.channels == 3) {
        return false;
    }

    var at: usize = 3;

    while (at < bytes.len) : (at += 4) {
        if (bytes[at] != 255) {
            return true;
        }
    }

    return false;
}

/// The size `apply` leaves an image of `size`.
pub fn size_after(size: image.Size, params: image.Params) image.Size {
    std.debug.assert(size.width > 0 and size.height > 0);

    if (params.width != null and params.height != null) {
        const scaled = if (params.fit == .cover) covering(size, params) else size;

        return .{
            .width = @min(@max(params.width.?, 1), scaled.width),
            .height = @min(@max(params.height.?, 1), scaled.height),
        };
    }

    if (params.width) |width| {
        if (width > 0 and width < size.width) {
            const height = @max(1, @as(u64, size.height) * width / size.width);

            return .{
                .width = width,
                .height = @intCast(height),
            };
        }
    } else if (params.height) |height| {
        if (height > 0 and height < size.height) {
            const width = @max(1, @as(u64, size.width) * height / size.height);

            return .{
                .width = @intCast(width),
                .height = height,
            };
        }
    }

    return size;
}

/// The size it is scaled to before the cut: just covering what is asked, never larger.
fn covering(size: image.Size, params: image.Params) image.Size {
    std.debug.assert(size.width > 0 and size.height > 0);

    const across = ratio(@max(params.width.?, 1), size.width);
    const down = ratio(@max(params.height.?, 1), size.height);
    const scale = @min(@max(across, down), 1.0);

    std.debug.assert(scale > 0);

    return .{
        .width = @max(1, scaled_side(size.width, scale)),
        .height = @max(1, scaled_side(size.height, scale)),
    };
}

fn scaled_side(side: u32, scale: f64) u32 {
    std.debug.assert(scale > 0 and scale <= 1.0);

    return @intFromFloat(@as(f64, @floatFromInt(side)) * scale);
}

/// Crop, cover or resize as `params` ask; never past the image's own size.
pub fn apply(pixels: *Pixels, allocator: std.mem.Allocator, params: image.Params) image.Error!void {
    std.debug.assert(pixels.width > 0 and pixels.height > 0);
    std.debug.assert(params.focal_x <= 100 and params.focal_y <= 100);

    const size: image.Size = .{
        .width = pixels.width,
        .height = pixels.height,
    };
    const after = size_after(size, params);

    if (params.width == null or params.height == null) {
        return pixels.resize(allocator, after.width, after.height);
    }

    if (params.fit == .cover) {
        const scaled = covering(size, params);

        try pixels.resize(allocator, scaled.width, scaled.height);
    }

    try pixels.crop(allocator, after.width, after.height, .{
        .x_percent = params.focal_x,
        .y_percent = params.focal_y,
    });
}

fn ratio(target: u32, actual: u32) f64 {
    std.debug.assert(actual > 0);
    std.debug.assert(target > 0);

    return @as(f64, @floatFromInt(target)) / @as(f64, @floatFromInt(actual));
}

fn resize(pixels: *Pixels, allocator: std.mem.Allocator, width: u32, height: u32) image.Error!void {
    std.debug.assert(width > 0 and width <= pixels.width);
    std.debug.assert(height > 0 and height <= pixels.height);

    if (width == pixels.width and height == pixels.height) {
        return;
    }

    const source = pixels.view();
    const out = try allocator.alloc(u8, @as(usize, width) * height * pixels.channels);
    errdefer allocator.free(out);

    const layout: api.stbir_pixel_layout = if (pixels.channels == 4)
        api.STBIR_RGBA
    else
        api.STBIR_RGB;
    const resized = api.stbir_resize_uint8_linear(
        source.bytes.ptr,
        @intCast(source.width),
        @intCast(source.height),
        0,
        out.ptr,
        @intCast(width),
        @intCast(height),
        0,
        layout,
    );

    if (resized == null) {
        return error.Resize;
    }

    pixels.replace(allocator, out, width, height);
}

pub const Focal = struct {
    x_percent: u8,
    y_percent: u8,
};

/// Cut `width` × `height` with the focal point as near the middle as the edges allow.
pub fn crop(
    pixels: *Pixels,
    allocator: std.mem.Allocator,
    width: u32,
    height: u32,
    focal: Focal,
) image.Error!void {
    std.debug.assert(width > 0 and width <= pixels.width);
    std.debug.assert(height > 0 and height <= pixels.height);

    if (width == pixels.width and height == pixels.height) {
        return;
    }

    const left = origin(pixels.width, width, focal.x_percent);
    const top = origin(pixels.height, height, focal.y_percent);
    const source = pixels.view();
    const source_stride = @as(usize, source.width) * source.channels;
    const stride = @as(usize, width) * source.channels;
    const out = try allocator.alloc(u8, stride * height);

    for (0..height) |row| {
        const from = (top + row) * source_stride + @as(usize, left) * source.channels;

        @memcpy(out[row * stride ..][0..stride], source.bytes[from..][0..stride]);
    }

    pixels.replace(allocator, out, width, height);
}

fn origin(whole: u32, part: u32, percent: u8) u32 {
    std.debug.assert(part <= whole);
    std.debug.assert(percent <= 100);

    const centre = @divTrunc(@as(i64, whole) * percent, 100);
    const ideal = centre - @as(i64, part / 2);
    const clamped = std.math.clamp(ideal, 0, @as(i64, whole - part));

    return @intCast(clamped);
}

/// `out` is the image from here on.
pub fn replace(
    pixels: *Pixels,
    allocator: std.mem.Allocator,
    out: []u8,
    width: u32,
    height: u32,
) void {
    std.debug.assert(out.len == @as(usize, width) * height * pixels.channels);
    std.debug.assert(width > 0 and height > 0);

    if (pixels.owned) |owned| {
        allocator.free(owned);
    }

    pixels.owned = out;
    pixels.width = width;
    pixels.height = height;
}

test "origin: centred on the focal point, held inside the edges" {
    try std.testing.expectEqual(@as(u32, 1), origin(4, 2, 50));
    try std.testing.expectEqual(@as(u32, 0), origin(10, 4, 0));
    try std.testing.expectEqual(@as(u32, 6), origin(10, 4, 100));
    try std.testing.expectEqual(@as(u32, 0), origin(4, 4, 30));
}
