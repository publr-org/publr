//! What reading one AVIF may cost. Its header does not tell: a tile of it may be larger than
//! it says, and its data may hold any number of pictures that are never shown. So the
//! decoder takes its pictures' memory here, where their pixels are counted. The build has
//! libavif open the decoder through `opened`.

const std = @import("std");
const api = @import("../api.zig").api;

const alignment = api.DAV1D_PICTURE_ALIGNMENT;
/// AV1 works in squares of this side, so it writes pictures up to a multiple of it.
const block_side: u32 = 128;
/// As `DAV1D_ERR(ENOMEM)`: the decoder gives up.
const refused: c_int = -@as(c_int, @backingInt(std.c.E.NOMEM));

/// One picture and its alpha, twice over: some files hold a picture in steps.
const times_shown_max: u32 = 4;
/// So small pictures, which take whole squares, have room too.
const spare_pixels: u32 = 1 << 20;

/// The library calls back with no word of whose work it is; it runs on the caller's thread.
const Left = struct {
    threadlocal var pixels: u64 = 0;
};

/// Before each read, for a picture of so many pixels.
pub fn allow(pixels: u64) void {
    std.debug.assert(pixels > 0);

    Left.pixels = pixels * times_shown_max + spare_pixels;
}

pub fn opened(
    context: [*c]?*api.Dav1dContext,
    settings: [*c]const api.Dav1dSettings,
) callconv(.c) c_int {
    std.debug.assert(settings != null);

    var counted = settings.*;

    std.debug.assert(counted.n_threads == 1);

    counted.allocator = .{
        .cookie = null,
        .alloc_picture_callback = take,
        .release_picture_callback = give_back,
    };

    return api.dav1d_open(context, &counted);
}

fn take(asked: [*c]api.Dav1dPicture, _: ?*anyopaque) callconv(.c) c_int {
    const picture = &asked.*;

    std.debug.assert(picture.p.w > 0 and picture.p.h > 0);

    const width = std.mem.alignForward(u64, @intCast(picture.p.w), block_side);
    const height = std.mem.alignForward(u64, @intCast(picture.p.h), block_side);

    if (width * height > Left.pixels) {
        Left.pixels = 0;
        return refused;
    }

    Left.pixels -= width * height;

    const planes: Planes = .init(&picture.p, width, height);
    var memory: ?*anyopaque = null;

    if (std.c.posix_memalign(&memory, alignment, planes.len()) != 0) {
        return refused;
    }

    const bytes: [*]u8 = @ptrCast(memory.?);

    picture.allocator_data = memory;
    picture.stride = .{ @intCast(planes.light_stride), @intCast(planes.color_stride) };
    picture.data = .{ bytes, null, null };

    if (planes.color > 0) {
        picture.data[1] = bytes + planes.light;
        picture.data[2] = bytes + planes.light + planes.color;
    }

    return 0;
}

fn give_back(picture: [*c]api.Dav1dPicture, _: ?*anyopaque) callconv(.c) void {
    std.debug.assert(picture != null);
    std.debug.assert(picture.*.allocator_data != null);

    std.c.free(picture.*.allocator_data);
}

const Planes = struct {
    light_stride: u64,
    color_stride: u64,
    light: u64,
    /// Each of the two; none in a picture of greys.
    color: u64,

    fn init(asked: *const api.Dav1dPictureParameters, width: u64, height: u64) Planes {
        std.debug.assert(width % block_side == 0 and height % block_side == 0);
        std.debug.assert(asked.bpc >= 8 and asked.bpc <= 12);

        const across = if (asked.bpc > 8) width * 2 else width;
        const light_stride = apart(across);
        const narrow = asked.layout != api.DAV1D_PIXEL_LAYOUT_I444;
        const low = asked.layout == api.DAV1D_PIXEL_LAYOUT_I420;
        const color_stride = if (asked.layout == api.DAV1D_PIXEL_LAYOUT_I400)
            0
        else
            apart(if (narrow) across / 2 else across);

        return .{
            .light_stride = light_stride,
            .color_stride = color_stride,
            .light = light_stride * height,
            .color = color_stride * if (low) height / 2 else height,
        };
    }

    /// Rows a round number of kilobytes apart push each other out of the processor's cache.
    fn apart(stride: u64) u64 {
        std.debug.assert(stride > 0);

        return if (stride % 1024 == 0) stride + alignment else stride;
    }

    /// With the room past the end that the decoder may read.
    fn len(planes: Planes) u64 {
        std.debug.assert(planes.light > 0);

        return planes.light + 2 * planes.color + alignment;
    }
};
