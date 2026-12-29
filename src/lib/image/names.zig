//! What a resized copy is called in the cache, and which type a browser is given.

const std = @import("std");
const image = @import("../image.zig");

const Format = image.Format;
const Params = image.Params;

/// WebP when the request's `Accept` takes it, else a JPEG or PNG for those files; null for
/// any other, whose copy is a PNG when it is transparent and a JPEG when not.
pub fn negotiate(accept: ?[]const u8, source_mime: []const u8) ?Format {
    std.debug.assert(source_mime.len > 0);

    const source = own_format(source_mime);
    const header = accept orelse return source;

    std.debug.assert(header.len <= 8 << 10);

    // An AVIF goes out as it is when its WebP would be larger, so WebP is for browsers that
    // take both; the few that take WebP alone get what every browser reads.
    const shows_avif = std.mem.indexOf(u8, header, "image/avif") != null;

    if (std.mem.eql(u8, source_mime, "image/avif") and !shows_avif) {
        return source;
    }

    if (image.webp_written and std.mem.indexOf(u8, header, "image/webp") != null) {
        return .webp;
    }

    return source;
}

/// The format a file is written in again when nothing else is asked; null for the types
/// written as another.
pub fn own_format(source_mime: []const u8) ?Format {
    std.debug.assert(source_mime.len > 0);

    if (std.mem.eql(u8, source_mime, "image/jpeg")) {
        return .jpeg;
    }

    return if (std.mem.eql(u8, source_mime, "image/png")) .png else null;
}

/// The name a processed copy is cached under, after the source's stem: `_w600`,
/// `_w80_h80_cover_fp30-20_q75.webp`. Defaults leave no mark; `.plain` is a JPEG or a PNG,
/// as its bytes say.
pub fn cache_suffix(
    buffer: *[image.suffix_len_max]u8,
    params: Params,
    format: ?Format,
    source_mime: []const u8,
) []const u8 {
    std.debug.assert(source_mime.len > 0);
    std.debug.assert(params.quality >= 1 and params.quality <= 100);

    var writer = std.Io.Writer.fixed(buffer);

    write_suffix(&writer, params, format, source_mime) catch unreachable;

    const written = writer.buffered();

    std.debug.assert(written.len < image.suffix_len_max);

    return written;
}

fn write_suffix(
    writer: *std.Io.Writer,
    params: Params,
    format: ?Format,
    source_mime: []const u8,
) std.Io.Writer.Error!void {
    std.debug.assert(params.focal_x <= 100 and params.focal_y <= 100);
    std.debug.assert(source_mime.len > 0);

    if (params.width) |width| {
        try writer.print("_w{d}", .{width});
    }

    if (params.height) |height| {
        try writer.print("_h{d}", .{height});
    }

    if (params.width != null and params.height != null) {
        if (params.fit == .cover) {
            try writer.writeAll("_cover");
        }

        if (params.focal_x != 50 or params.focal_y != 50) {
            try writer.print("_fp{d}-{d}", .{ params.focal_x, params.focal_y });
        }
    }

    if (params.quality != image.quality_default) {
        try writer.print("_q{d}", .{params.quality});
    }

    const known = format orelse {
        return writer.writeAll(".plain");
    };

    if (!std.mem.eql(u8, source_mime, known.mime_type())) {
        try writer.writeAll(known.extension());
    }
}

test "negotiate: WebP when accepted, else the source's format, else none" {
    const both = "image/avif,image/webp,*/*";

    try std.testing.expectEqual(Format.webp, negotiate(both, "image/jpeg").?);
    try std.testing.expectEqual(Format.webp, negotiate("image/webp", "image/png").?);
    try std.testing.expectEqual(Format.webp, negotiate("image/webp", "image/gif").?);
    try std.testing.expectEqual(Format.webp, negotiate(both, "image/avif").?);
    try std.testing.expectEqual(Format.jpeg, negotiate("text/html,*/*", "image/jpeg").?);
    try std.testing.expectEqual(Format.png, negotiate(null, "image/png").?);
    try std.testing.expect(negotiate("image/webp", "image/avif") == null);
    try std.testing.expect(negotiate("text/html,*/*", "image/webp") == null);
    try std.testing.expect(negotiate(null, "image/x-icon") == null);
}

test "cache_suffix: what differs from the defaults" {
    var buffer: [image.suffix_len_max]u8 = undefined;
    const cases = [_]struct {
        params: Params,
        format: ?Format,
        expected: []const u8,
    }{
        .{
            .params = .{
                .width = 600,
            },
            .format = .jpeg,
            .expected = "_w600",
        },
        .{
            .params = .{
                .width = 300,
            },
            .format = .webp,
            .expected = "_w300.webp",
        },
        .{
            .params = .{
                .width = 300,
            },
            .format = null,
            .expected = "_w300.plain",
        },
        .{
            .params = .{
                .height = 400,
            },
            .format = .jpeg,
            .expected = "_h400",
        },
        .{
            .params = .{
                .width = 80,
                .height = 80,
            },
            .format = .jpeg,
            .expected = "_w80_h80",
        },
        .{
            .params = .{
                .width = 80,
                .height = 80,
                .focal_x = 34,
                .focal_y = 25,
            },
            .format = .jpeg,
            .expected = "_w80_h80_fp34-25",
        },
        .{
            .params = .{
                .width = 80,
                .height = 80,
                .fit = .cover,
            },
            .format = .jpeg,
            .expected = "_w80_h80_cover",
        },
        .{
            .params = .{
                .width = 300,
                .quality = 80,
            },
            .format = .jpeg,
            .expected = "_w300_q80",
        },
        .{
            .params = .{},
            .format = .webp,
            .expected = ".webp",
        },
        .{
            .params = .{
                .focal_x = 10,
            },
            .format = .jpeg,
            .expected = "",
        },
    };

    for (cases) |case| {
        const suffix = cache_suffix(&buffer, case.params, case.format, "image/jpeg");

        try std.testing.expectEqualStrings(case.expected, suffix);
    }
}
