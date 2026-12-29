//! Resizing, type by type: small real files of each, moving, transparent, cut off, or
//! saying a size they must not be decoded at.

const std = @import("std");
const image = @import("../image.zig");
const encode = @import("encode.zig");

test "size_of: refuses what is not an image" {
    try std.testing.expect(try image.size_of("") == null);
    try std.testing.expect(try image.size_of("not an image at all") == null);
}

test "process: resizes a PNG by width, keeping the ratio" {
    const allocator = std.testing.allocator;
    const source = try encode.sample_png(allocator, 8, 4);
    defer allocator.free(source);

    try std.testing.expectEqual(image.Size{
        .width = 8,
        .height = 4,
    }, (try image.size_of(source)).?);

    const resized = try image.process(allocator, source, .{
        .width = 4,
    });
    defer allocator.free(resized.bytes);

    try std.testing.expectEqual(@as(u32, 4), resized.width);
    try std.testing.expectEqual(@as(u32, 2), resized.height);
    try std.testing.expectEqual(image.Format.png, resized.format);
    try std.testing.expectEqual(image.Size{
        .width = 4,
        .height = 2,
    }, (try image.size_of(resized.bytes)).?);
}

test "process: never upscales, crops and covers, writes JPEG and WebP" {
    const allocator = std.testing.allocator;
    const source = try encode.sample_png(allocator, 8, 4);
    defer allocator.free(source);

    const same = try image.process(allocator, source, .{
        .width = 100,
    });
    defer allocator.free(same.bytes);

    try std.testing.expectEqual(@as(u32, 8), same.width);

    const cropped = try image.process(allocator, source, .{
        .width = 2,
        .height = 2,
        .format = .jpeg,
    });
    defer allocator.free(cropped.bytes);

    try std.testing.expectEqual(image.Size{
        .width = 2,
        .height = 2,
    }, (try image.size_of(cropped.bytes)).?);

    const covered = try image.process(allocator, source, .{
        .width = 2,
        .height = 2,
        .fit = .cover,
        .format = .webp,
    });
    defer allocator.free(covered.bytes);

    try std.testing.expectEqual(@as(u32, 2), covered.width);
    try std.testing.expect(std.mem.startsWith(u8, covered.bytes, "RIFF"));
    try std.testing.expectError(error.Decode, image.process(allocator, "nope", .{
        .width = 2,
    }));
}

const samples = @import("samples.zig");

test "processable: every type with pixels" {
    for ([_][]const u8{
        "image/jpeg", "image/png", "image/gif",    "image/webp",
        "image/avif", "image/bmp", "image/x-icon",
    }) |mime_type| {
        try std.testing.expect(image.processable(mime_type));
    }

    try std.testing.expect(!image.processable("image/svg+xml"));
    try std.testing.expect(!image.processable("application/pdf"));
}

const Still = struct {
    source: []const u8,
    size: image.Size,
    transparent: bool,
};

const stills = [_]Still{
    .{
        .source = samples.webp_transparent,
        .size = .{
            .width = 32,
            .height = 24,
        },
        .transparent = true,
    },
    .{
        .source = samples.avif,
        .size = .{
            .width = 32,
            .height = 24,
        },
        .transparent = false,
    },
    .{
        .source = samples.avif_transparent,
        .size = .{
            .width = 32,
            .height = 24,
        },
        .transparent = true,
    },
    .{
        .source = samples.bmp,
        .size = .{
            .width = 32,
            .height = 24,
        },
        .transparent = false,
    },
    .{
        .source = samples.ico,
        .size = .{
            .width = 32,
            .height = 32,
        },
        .transparent = true,
    },
};

test "copy_of: WebP where it is taken, else a PNG for what is transparent and a JPEG" {
    const allocator = std.testing.allocator;

    for (stills) |still| {
        try std.testing.expectEqual(still.size, (try image.size_of(still.source)).?);

        for ([_]?image.Format{ .webp, null }) |format| {
            const made = (try image.copy_of(allocator, still.source, .{
                .width = 8,
                .format = format,
            })).?;
            defer allocator.free(made.bytes);

            const plain: image.Format = if (still.transparent) .png else .jpeg;

            try std.testing.expectEqual(format orelse plain, made.format);
            try std.testing.expectEqual(@as(u32, 8), (try image.size_of(made.bytes)).?.width);
            try std.testing.expectEqual(still.size.height / 4, made.height);
            try expect_corner(made.bytes, still.transparent);
        }
    }
}

/// The top left pixel of a copy: clear in the transparent samples, dark in the others.
fn expect_corner(bytes: []const u8, transparent: bool) !void {
    std.debug.assert(bytes.len > 0);

    const Pixels = @import("pixels.zig");
    const allocator = std.testing.allocator;
    var pixels = if (image.kind_of(bytes).? == .webp)
        try @import("webp.zig").decode(allocator, bytes)
    else
        try Pixels.decode(bytes, null);
    defer pixels.deinit(allocator);

    const first = pixels.view().bytes[0..pixels.channels];

    try std.testing.expectEqual(transparent, pixels.transparent());

    if (transparent) {
        try std.testing.expectEqual(@as(u8, 0), first[3]);
    } else {
        try std.testing.expect(first[0] < 60 and first[1] < 60 and first[2] > 90);
    }
}

test "copy_of: an icon's largest picture, less what its mask leaves out" {
    const allocator = std.testing.allocator;
    const made = (try image.copy_of(allocator, samples.ico_masked, .{})).?;
    defer allocator.free(made.bytes);

    try std.testing.expectEqual(image.Format.png, made.format);

    var pixels = try @import("pixels.zig").decode(made.bytes, null);
    defer pixels.deinit(allocator);

    try std.testing.expectEqual(@as(u32, 2), pixels.width);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 255, 0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 0, 255, 0, 0, 255 },
        pixels.view().bytes,
    );
}

test "copy_of: what moves goes on moving, as WebP, or stays as it is" {
    const allocator = std.testing.allocator;
    const webp = @import("webp.zig");

    for ([_][]const u8{ samples.moving_gif, samples.webp_moving }) |source| {
        const made = (try image.copy_of(allocator, source, .{
            .width = 2,
            .format = .webp,
        })).?;
        defer allocator.free(made.bytes);

        const facts = try webp.Reader.facts_of(made.bytes);

        try std.testing.expectEqual(@as(u32, 3), facts.frames);
        try std.testing.expectEqual(@as(u32, 2), facts.size.width);
        try std.testing.expectEqual(@as(u32, 0), facts.plays);

        for ([_]?image.Format{ null, .jpeg, .png }) |format| {
            try std.testing.expect(try image.copy_of(allocator, source, .{
                .width = 2,
                .format = format,
            }) == null);
        }
    }
}

test "copy_of: past the limits, told from the header, the file as it is" {
    const allocator = std.testing.allocator;
    const huge = "\xff\xff\xff\xff";
    const cases = [_]struct {
        source: []const u8,
        at: u32,
        side: []const u8,
    }{
        .{
            .source = samples.moving_gif,
            .at = 6,
            .side = huge,
        },
        .{
            .source = samples.webp_moving,
            .at = 24,
            .side = "\xff\x3f\x00\xff\x3f\x00",
        },
        .{
            .source = samples.webp_transparent,
            .at = 24,
            .side = "\xff\x3f\x00\xff\x3f\x00",
        },
        .{
            .source = samples.bmp,
            .at = 18,
            .side = "\x00\x40\x00\x00\x00\x40\x00\x00",
        },
        .{
            .source = samples.ico_masked,
            .at = 38 + 48 + 4,
            .side = "\x00\x40\x00\x00\x00\x40\x00\x00",
        },
        .{
            .source = samples.avif,
            .at = @intCast(std.mem.indexOf(u8, samples.avif, "ispe").? + 8),
            .side = "\x00\x00\x40\x00\x00\x00\x40\x00",
        },
    };

    for (cases) |case| {
        const source = try allocator.dupe(u8, case.source);
        defer allocator.free(source);

        @memcpy(source[case.at..][0..case.side.len], case.side);

        try std.testing.expect(try image.copy_of(allocator, source, .{
            .width = 2,
            .format = .webp,
        }) == null);
    }
}

test "copy_of: a moving picture over the pixels one may hold is kept as it is, however few move" {
    const allocator = std.testing.allocator;
    // Two pictures on 7000 x 7000: under what an animation may read in all, over one canvas.
    const third = std.mem.lastIndexOf(u8, samples.moving_gif, "\x21\xf9").?;
    const source = try std.mem.concat(allocator, u8, &.{ samples.moving_gif[0..third], ";" });
    defer allocator.free(source);

    std.mem.writeInt(u16, source[6..8], 7000, .little);
    std.mem.writeInt(u16, source[8..10], 7000, .little);

    try std.testing.expect(try image.copy_of(allocator, source, .{
        .width = 4,
        .format = .webp,
    }) == null);
}

test "copy_of: a file cut off anywhere is made, kept or refused, never a crash" {
    const allocator = std.testing.allocator;

    for ([_][]const u8{
        samples.moving_gif,  samples.webp_moving,      samples.webp_transparent,
        samples.avif,        samples.avif_transparent, samples.ico_masked,
        samples.bmp[0..200],
    }) |whole| {
        for (12..whole.len) |cut| {
            // A copy of exactly that length, so a read past it is one out of bounds.
            const source = try allocator.dupe(u8, whole[0..cut]);
            defer allocator.free(source);

            const made = image.copy_of(allocator, source, .{
                .width = 2,
                .format = .webp,
            }) catch |err| {
                try std.testing.expectEqual(error.Decode, err);
                continue;
            } orelse continue;

            allocator.free(made.bytes);
        }
    }
}

test "copy_of: the original where no copy would be smaller, never for a browser it may not suit" {
    const allocator = std.testing.allocator;

    // At its own size a WebP only loses; asked for by hand it is written all the same.
    for ([_]bool{ true, false }) |or_original| {
        const made = try image.copy_of(allocator, samples.webp_transparent, .{
            .width = 100,
            .format = .webp,
            .or_original = or_original,
        });
        defer if (made) |copy| allocator.free(copy.bytes);

        try std.testing.expectEqual(or_original, made == null);
    }

    const plain = (try image.copy_of(allocator, samples.webp_transparent, .{
        .width = 100,
        .or_original = true,
    })).?;
    defer allocator.free(plain.bytes);

    try std.testing.expectEqual(image.Format.png, plain.format);
    try std.testing.expectEqual(@as(u32, 32), plain.width);

    // Cut to another shape, a copy answers even when it is larger.
    const cut = (try image.copy_of(allocator, samples.moving_gif, .{
        .width = 4,
        .height = 2,
        .format = .webp,
        .or_original = true,
    })).?;
    defer allocator.free(cut.bytes);

    try std.testing.expect(cut.bytes.len > samples.moving_gif.len);
    try std.testing.expect(try image.copy_of(allocator, samples.moving_gif, .{
        .width = 2,
        .format = .webp,
        .or_original = true,
    }) == null);
}
