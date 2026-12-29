//! WebP read through libwebp, still or moving, and the moving ones written. The browser
//! build has none of it.

const std = @import("std");
const api = @import("api.zig").api;
const image = @import("../image.zig");
const Pixels = @import("pixels.zig");

const Error = image.Error;

/// Whether the file says it moves, in its extended header.
pub fn moves(bytes: []const u8) bool {
    std.debug.assert(std.mem.startsWith(u8, bytes, "RIFF"));

    const extended = bytes.len > 20 and std.mem.eql(u8, bytes[12..16], "VP8X");

    return extended and bytes[20] & 0x02 != 0;
}

pub fn decode(allocator: std.mem.Allocator, source: []const u8) Error!Pixels {
    std.debug.assert(source.len > 0);

    var config: api.WebPDecoderConfig = undefined;

    if (api.WebPInitDecoderConfig(&config) == 0) {
        return error.Decode;
    }

    try checked(api.WebPGetFeatures(source.ptr, source.len, &config.input));

    const input = config.input;

    if (input.width <= 0 or input.height <= 0 or input.has_animation != 0) {
        return error.Decode;
    }

    const width: u32 = @intCast(input.width);
    const height: u32 = @intCast(input.height);

    if (@as(u64, width) * height > image.pixels_max) {
        return error.TooLarge;
    }

    const channels: u32 = if (input.has_alpha != 0) 4 else 3;
    const out = try allocator.alloc(u8, @as(usize, width) * height * channels);
    errdefer allocator.free(out);

    config.output.colorspace = if (channels == 4) api.MODE_RGBA else api.MODE_RGB;
    config.output.is_external_memory = 1;
    config.output.u.RGBA = .{
        .rgba = out.ptr,
        .stride = @intCast(width * channels),
        .size = out.len,
    };

    checked(api.WebPDecode(source.ptr, source.len, &config)) catch |err| {
        return if (err == error.OutOfMemory) short_of_memory(allocator, out.len) else err;
    };

    return .{
        .owned = out,
        .width = width,
        .height = height,
        .channels = channels,
        // 2 is the lossless kind, whose edges stay sharp when written lossless again.
        .photo = input.format != 2,
    };
}

/// libwebp says a transparency it cannot read is memory it did not get. As much memory as
/// the picture takes, asked for again, tells which it was.
fn short_of_memory(allocator: std.mem.Allocator, len: u64) Error {
    std.debug.assert(len > 0);

    const again = allocator.alloc(u8, @intCast(len)) catch |err| return err;

    allocator.free(again);

    return error.Decode;
}

fn checked(status: api.VP8StatusCode) Error!void {
    if (status == api.VP8_STATUS_OK) {
        return;
    }

    return if (status == api.VP8_STATUS_OUT_OF_MEMORY) error.OutOfMemory else error.Decode;
}

/// The pictures of a moving WebP, each as the whole canvas is shown.
pub const Reader = struct {
    decoder: *api.WebPAnimDecoder,
    info: api.WebPAnimInfo,
    shown_until_ms: u32 = 0,

    pub const Facts = struct {
        size: image.Size,
        frames: u32,
        plays: u32,
    };

    pub const Frame = struct {
        pixels: []const u8,
        delay_ms: u32,
    };

    /// Read from the file's chunks, without decoding a picture or making a canvas.
    pub fn facts_of(source: []const u8) Error!Facts {
        std.debug.assert(source.len > 0);

        const data: api.WebPData = .{
            .bytes = source.ptr,
            .size = source.len,
        };
        const demuxer = api.WebPDemux(&data) orelse return error.Decode;
        defer api.WebPDemuxDelete(demuxer);

        const facts: Facts = .{
            .size = .{
                .width = api.WebPDemuxGetI(demuxer, api.WEBP_FF_CANVAS_WIDTH),
                .height = api.WebPDemuxGetI(demuxer, api.WEBP_FF_CANVAS_HEIGHT),
            },
            .frames = api.WebPDemuxGetI(demuxer, api.WEBP_FF_FRAME_COUNT),
            .plays = api.WebPDemuxGetI(demuxer, api.WEBP_FF_LOOP_COUNT),
        };

        if (facts.frames == 0 or facts.size.width == 0 or facts.size.height == 0) {
            return error.Decode;
        }

        return facts;
    }

    /// `source` must outlive the reader, and `facts_of` have read it.
    pub fn init(source: []const u8) Error!Reader {
        std.debug.assert(source.len > 0);

        const data: api.WebPData = .{
            .bytes = source.ptr,
            .size = source.len,
        };
        var features: api.WebPBitstreamFeatures = undefined;

        try checked(api.WebPGetFeatures(source.ptr, source.len, &features));

        // The file reads, so what fails here is the canvas's memory.
        const decoder = api.WebPAnimDecoderNew(&data, null) orelse return error.OutOfMemory;
        errdefer api.WebPAnimDecoderDelete(decoder);

        var info: api.WebPAnimInfo = undefined;

        if (api.WebPAnimDecoderGetInfo(decoder, &info) == 0) {
            return error.Decode;
        }

        return .{
            .decoder = decoder,
            .info = info,
        };
    }

    pub fn deinit(reader: *Reader) void {
        std.debug.assert(reader.info.frame_count > 0);

        api.WebPAnimDecoderDelete(reader.decoder);
        reader.* = undefined;
    }

    pub fn next(reader: *Reader) Error!?Frame {
        if (api.WebPAnimDecoderHasMoreFrames(reader.decoder) == 0) {
            return null;
        }

        var pixels: [*c]u8 = null;
        var until_ms: c_int = 0;

        if (api.WebPAnimDecoderGetNext(reader.decoder, &pixels, &until_ms) == 0) {
            return error.Decode;
        }

        std.debug.assert(pixels != null);

        const until: u32 = @intCast(@max(until_ms, 0));
        const len = @as(usize, reader.info.canvas_width) * reader.info.canvas_height * 4;

        defer reader.shown_until_ms = until;

        return .{
            .pixels = pixels[0..len],
            .delay_ms = until -| reader.shown_until_ms,
        };
    }
};

/// A moving WebP written picture by picture; only what changes between two is kept.
pub const Writer = struct {
    encoder: *api.WebPAnimEncoder,
    config: api.WebPConfig,
    size: image.Size,
    at_ms: u32 = 0,

    /// The longest a written animation may run: its times are 32-bit milliseconds.
    const at_ms_max: u32 = 24 * 60 * 60 * 1000;

    pub fn init(size: image.Size, plays: u32, quality: u8) Error!Writer {
        std.debug.assert(size.width > 0 and size.height > 0);
        std.debug.assert(quality >= 1 and quality <= 100);

        var options: api.WebPAnimEncoderOptions = undefined;
        var config: api.WebPConfig = undefined;

        if (api.WebPAnimEncoderOptionsInit(&options) == 0 or api.WebPConfigInit(&config) == 0) {
            return error.Encode;
        }

        options.anim_params.loop_count = @intCast(@min(plays, std.math.maxInt(u16)));
        config.quality = @floatFromInt(quality);
        config.method = method;

        return .{
            .encoder = api.WebPAnimEncoderNew(
                @intCast(size.width),
                @intCast(size.height),
                &options,
            ) orelse return error.OutOfMemory,
            .config = config,
            .size = size,
        };
    }

    /// How hard libwebp looks for a smaller file, 0 to 6: a moving picture is many pictures,
    /// and the server answers nothing else meanwhile.
    const method: c_int = 2;

    pub fn deinit(writer: *Writer) void {
        std.debug.assert(writer.at_ms <= at_ms_max);

        api.WebPAnimEncoderDelete(writer.encoder);
        writer.* = undefined;
    }

    pub fn add(writer: *Writer, pixels: Pixels.View, delay_ms: u32) Error!void {
        std.debug.assert(pixels.channels == 4);
        std.debug.assert(pixels.width == writer.size.width and
            pixels.height == writer.size.height);

        if (delay_ms > at_ms_max - writer.at_ms) {
            return error.TooLarge;
        }

        var frame: api.WebPPicture = undefined;

        if (api.WebPPictureInit(&frame) == 0) {
            return error.Encode;
        }

        defer api.WebPPictureFree(&frame);

        frame.use_argb = 1;
        frame.width = @intCast(pixels.width);
        frame.height = @intCast(pixels.height);

        const stride: c_int = @intCast(pixels.width * 4);

        if (api.WebPPictureImportRGBA(&frame, pixels.bytes.ptr, stride) == 0) {
            return failure(&frame);
        }

        const at: c_int = @intCast(writer.at_ms);

        if (api.WebPAnimEncoderAdd(writer.encoder, &frame, at, &writer.config) == 0) {
            return failure(&frame);
        }

        writer.at_ms += delay_ms;
    }

    fn failure(frame: *const api.WebPPicture) Error {
        const memory = frame.error_code == api.VP8_ENC_ERROR_OUT_OF_MEMORY or
            frame.error_code == api.VP8_ENC_ERROR_BITSTREAM_OUT_OF_MEMORY;

        std.debug.assert(frame.use_argb == 1);

        return if (memory) error.OutOfMemory else error.Encode;
    }

    /// The whole file, from `allocator`; nothing is added after.
    pub fn finish(writer: *Writer, allocator: std.mem.Allocator) Error![]u8 {
        std.debug.assert(writer.at_ms <= at_ms_max);

        const ends: c_int = @intCast(writer.at_ms);

        if (api.WebPAnimEncoderAdd(writer.encoder, null, ends, null) == 0) {
            return error.Encode;
        }

        var data: api.WebPData = .{
            .bytes = null,
            .size = 0,
        };

        if (api.WebPAnimEncoderAssemble(writer.encoder, &data) == 0) {
            return error.Encode;
        }

        defer api.WebPFree(@constCast(data.bytes));

        std.debug.assert(data.size > 0);

        return allocator.dupe(u8, data.bytes[0..data.size]);
    }
};
