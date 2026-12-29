const std = @import("std");
const files_module = @import("../../lib/files.zig");
const samples = @import("../../lib/image/samples.zig");
const encode = @import("../../lib/image/encode.zig");
const image = @import("../../lib/image.zig");
const media = @import("../../operations/media.zig");
const registry = @import("../../server/registry.zig");
const routes = @import("../../server/routes.zig");
const sdk = @import("../../sdk.zig");
const admin = @import("../admin.zig");

const both = "image/avif,image/webp,*/*";

const Asked = struct {
    query: []const u8,
    accept: []const u8 = "*/*",
    mime_type: []const u8,
};

const Case = struct {
    filename: []const u8,
    bytes: []const u8,
    asked: []const Asked,
};

const cases = [_]Case{
    .{
        .filename = "clear.webp",
        .bytes = samples.webp_transparent,
        .asked = &.{
            .{
                .query = "?w=8",
                .accept = both,
                .mime_type = "image/webp",
            },
            .{
                .query = "?w=8",
                .mime_type = "image/png",
            },
        },
    },
    .{
        .filename = "photo.avif",
        .bytes = samples.avif,
        .asked = &.{
            .{
                .query = "?w=8",
                .accept = both,
                .mime_type = "image/webp",
            },
            // It takes WebP alone, so nothing says it could show the original.
            .{
                .query = "?w=8",
                .accept = "image/webp",
                .mime_type = "image/jpeg",
            },
        },
    },
    .{
        .filename = "photo.bmp",
        .bytes = samples.bmp,
        .asked = &.{
            .{
                .query = "?w=8",
                .accept = both,
                .mime_type = "image/webp",
            },
            .{
                .query = "?w=8",
                .mime_type = "image/jpeg",
            },
        },
    },
    .{
        .filename = "icon.ico",
        .bytes = samples.ico,
        .asked = &.{
            .{
                .query = "?w=8",
                .mime_type = "image/png",
            },
        },
    },
    .{
        .filename = "moving.gif",
        .bytes = samples.moving_gif,
        .asked = &.{
            .{
                .query = "?w=2&h=1",
                .accept = both,
                .mime_type = "image/webp",
            },
            .{
                .query = "?w=2&h=1",
                .mime_type = "image/gif",
            },
        },
    },
    .{
        .filename = "drawing.svg",
        .bytes = "<svg xmlns=\"http://www.w3.org/2000/svg\"><path d=\"M0 0h9\"/></svg>",
        .asked = &.{
            .{
                .query = "?w=8",
                .accept = both,
                .mime_type = "image/svg+xml",
            },
        },
    },
};

test "media over http: every type comes smaller as a type the browser takes, or as it is" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", arena);
    var disk = try files_module.Disk.open(std.testing.io, root);
    defer disk.close();

    var flow: admin.Flow = .{
        .inner = undefined,
    };
    var project: routes.Project = .{
        .connection = &harness.fixture.connection,
        .auth = &harness.auth,
        .io = std.testing.io,
    };

    project.files = .{
        .disk = &disk,
    };
    flow.inner.init(project, arena);

    var system = harness.ctx(.system);
    system.files = project.files;
    try registry.SDK.bootstrap(&system);

    for (cases) |case| {
        const key = try uploaded(&system, case.filename, case.bytes);

        for (case.asked) |asked| {
            // Made, then read back from the cache.
            for (0..2) |_| {
                const answer = try get(&flow, arena, key, asked);

                try std.testing.expectEqual(.ok, answer.status);
                try std.testing.expectEqualStrings(
                    asked.mime_type,
                    answer.header("Content-Type").?,
                );
            }
        }
    }

    try whole_when_it_cannot_be_smaller(&system);
    try sealed_never_copied(&system, &flow, arena);

    // What is asked is what the file is: no copy, and none named for nothing.
    const png = try encode.sample_png(arena, 8, 4);
    const key = try uploaded(&system, "same.png", png);
    const same = try get(&flow, arena, key, .{
        .query = "?q=90",
        .mime_type = "image/png",
    });

    try std.testing.expectEqual(.ok, same.status);
    try std.testing.expectEqualSlices(u8, png, same.body);
}

/// Told from the cache the second time: on a running server a caller asks until it is there.
fn whole_when_it_cannot_be_smaller(system: *sdk.Ctx) !void {
    const key = try uploaded(system, "still.gif", samples.moving_gif);
    const params: image.Params = .{
        .width = 2,
        .format = .png,
    };
    const files = system.files.?;

    std.debug.assert(key.len > 0);

    for (0..2) |round| {
        const before = try media.read.cached(system.arena, files, key, params, "_w2.png");

        try std.testing.expectEqual(round == 1, before != null);

        const whole = try registry.SDK.dispatch(system, media.Read, .{
            .key = key,
            .width = 2,
            .format = "png",
        });

        try std.testing.expectEqualStrings("image/gif", whole.mime_type);
        try std.testing.expectEqual(@as(u64, samples.moving_gif.len), whole.size);
    }
}

/// A copy of a sealed file would lie in the cache in clear.
fn sealed_never_copied(system: *sdk.Ctx, flow: *admin.Flow, arena: std.mem.Allocator) !void {
    std.debug.assert(system.files != null);

    for ([_]Case{
        .{
            .filename = "sealed.webp",
            .bytes = samples.webp_transparent,
            .asked = &.{},
        },
        .{
            .filename = "sealed.avif",
            .bytes = samples.avif,
            .asked = &.{},
        },
    }) |case| {
        const key = try uploaded(system, case.filename, case.bytes);

        try system.db.exec(
            "UPDATE media SET vault = 'clinic.letters' WHERE storage_key LIKE '%sealed%'",
        );

        // The site holds no key of that vault: neither way hands the file out.
        const served = try get(flow, arena, key, .{
            .query = "?w=8",
            .accept = both,
            .mime_type = "",
        });

        try std.testing.expectEqual(.service_unavailable, served.status);
        try std.testing.expectError(error.Failed, registry.SDK.dispatch(system, media.Read, .{
            .key = key,
            .width = 8,
        }));

        const name = try media.read.cache_key(arena, key, "_w8.webp");

        try std.testing.expectError(
            error.NotFound,
            system.files.?.read(arena, .cache, name, 1 << 20),
        );
    }
}

fn uploaded(system: *sdk.Ctx, filename: []const u8, bytes: []const u8) ![]const u8 {
    std.debug.assert(filename.len > 0);
    std.debug.assert(bytes.len > 0);

    try system.files.?.write(.incoming, "upload0001", bytes);

    const kept = try registry.SDK.dispatch(system, media.Upload, .{
        .upload = "upload0001",
        .filename = filename,
    });

    return kept.key;
}

fn get(
    flow: *admin.Flow,
    arena: std.mem.Allocator,
    key: []const u8,
    asked: Asked,
) !@import("../../lib/http.zig").Response {
    std.debug.assert(key.len > 0);

    const head = try std.fmt.allocPrint(
        arena,
        "GET /media/{s}{s} HTTP/1.1\r\nHost: h\r\nAccept: {s}\r\n\r\n",
        .{ key, asked.query, asked.accept },
    );

    return flow.inner.call(head, "");
}
