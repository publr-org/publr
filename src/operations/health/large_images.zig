//! Health's large images: every image in the media library of 10 MiB or more, largest
//! first. The store reads one page a statement; the cursor is the last file's size and
//! record, `<size>:<record>`.
const std = @import("std");
const public = @import("../../publr/operations/health/large_images.zig");
const sdk = @import("../../sdk.zig");
const store = @import("../../store.zig");
const library = @import("../media/library.zig");
const content_types = @import("../content_type.zig");
const media = @import("../../model.zig").media;

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

pub const Image = public.Image;
pub const threshold_bytes = store.media.large.threshold_bytes;

const record_len_max: u32 = 128;

/// The file a page continues after, from a page's `next`; Invalid when it is not one.
fn after_of(text: []const u8) Error!?store.media.large.After {
    std.debug.assert(text.len < std.math.maxInt(u32));

    if (text.len == 0) {
        return null;
    }

    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return error.Invalid;
    // Dropped error: a size that is not a number, or too large for one, is not a cursor.
    const size = std.fmt.parseInt(i64, text[0..colon], 10) catch return error.Invalid;
    const record = text[colon + 1 ..];

    if (size < 0 or record.len == 0 or record.len > record_len_max) {
        return error.Invalid;
    }

    return .{
        .size = size,
        .record = record,
    };
}

/// The media types whose files the caller reaches, by handle, as a JSON array; empty for an
/// administrator, who reaches every one.
fn reached_types(ctx: *Ctx, granted: *const Grant) Error![]const u8 {
    std.debug.assert(granted.allows());
    std.debug.assert(media.type_handle.len > 0);

    if (granted.roles == null) {
        return "";
    }

    var reached: std.ArrayList([]const u8) = .empty;

    try reached.append(ctx.arena, media.type_handle);

    for (try store.media.own_types(ctx.db, ctx.arena, media.type_handle)) |own| {
        const row = try content_types.find_raw(ctx, own.id) orelse continue;

        if (library.reaches(granted, row.def)) {
            try reached.append(ctx.arena, own.handle);
        }
    }

    // JSON at the edge: SQLite reads the list from one bound value (`json_each`).
    return std.json.Stringify.valueAlloc(ctx.arena, reached.items, .{});
}

/// At most `limit` large images past `after` (a page's `next`), and the next page's start
/// when the page is full. Those of a type kept to roles the caller does not hold are left out.
pub fn images(ctx: *Ctx, granted: *const Grant, after: []const u8, limit: u32) Error!struct {
    images: []const Image,
    next: []const u8,
} {
    std.debug.assert(limit > 0);
    std.debug.assert(limit <= sdk.operation.page_limit_max);

    const from = try after_of(after);
    const types = try reached_types(ctx, granted);
    const rows = store.media.large.page(ctx.db, ctx.arena, from, limit, types) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Sqlite;
    };
    const out = try ctx.arena.alloc(Image, rows.len);

    for (rows, out) |row, *image| {
        image.* = .{
            .id = row.record,
            .type = row.type,
            .filename = row.filename,
            .size = @intCast(row.size),
            .width = if (row.width) |width| @intCast(width) else null,
            .height = if (row.height) |height| @intCast(height) else null,
        };
    }

    const next = if (rows.len < limit)
        ""
    else
        try std.fmt.allocPrint(ctx.arena, "{d}:{s}", .{
            rows[rows.len - 1].size,
            rows[rows.len - 1].record,
        });

    return .{
        .images = out,
        .next = next,
    };
}

pub const LargeImages = struct {
    pub const shape = public.LargeImages;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.now_ms >= 0);

        const found = try images(ctx, granted, in.after, sdk.operation.page_limit_max);

        return .{
            .images = found.images,
            .next = found.next,
        };
    }
};

const registry = @import("../../server/registry.zig");
const SDK = registry.SDK;
const mebibyte: i64 = 1 << 20;

pub const fixture = store.media.large.fixture;

test "large images: images of 10 MiB or more, largest first, a page at a time" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try SDK.bootstrap(&system);

    const files = [_]fixture.File{
        .{
            .record = "m_exact",
            .filename = "exact.png",
            .mime_type = "image/png",
            .size = 10 * mebibyte,
        },
        .{
            .record = "m_small",
            .filename = "small.jpg",
            .mime_type = "image/jpeg",
            .size = 9 * mebibyte,
        },
        .{
            .record = "m_video",
            .filename = "film.mp4",
            .mime_type = "video/mp4",
            .size = 50 * mebibyte,
        },
        .{
            .record = "m_trash",
            .filename = "gone.jpg",
            .mime_type = "image/jpeg",
            .size = 40 * mebibyte,
            .trashed = true,
        },
        .{
            .record = "m_big",
            .filename = "big.jpg",
            .mime_type = "image/jpeg",
            .size = 35 * mebibyte,
        },
        .{
            .record = "m_twin_a",
            .filename = "twin-a.jpg",
            .mime_type = "image/jpeg",
            .size = 20 * mebibyte,
        },
        .{
            .record = "m_twin_b",
            .filename = "twin-b.jpg",
            .mime_type = "image/jpeg",
            .size = 20 * mebibyte,
        },
    };

    for (files) |file| {
        try fixture.add(system.db, file);
    }

    var admin = harness.ctx(.{
        .user = .{
            .id = "u_ad",
            .roles = &.{"admin"},
        },
    });
    const all = try SDK.dispatch(&admin, LargeImages, .{});
    const order = [_][]const u8{ "m_big", "m_twin_b", "m_twin_a", "m_exact" };

    try std.testing.expectEqual(order.len, all.images.len);
    try std.testing.expectEqualStrings("", all.next);

    for (order, all.images) |wanted, image| {
        try std.testing.expectEqualStrings(wanted, image.id);
        try std.testing.expectEqualStrings("media", image.type);
    }

    try std.testing.expectEqual(@as(u64, 35 << 20), all.images[0].size);
    try std.testing.expectEqual(@as(?u32, 6000), all.images[0].width);
    try std.testing.expectEqualStrings("big.jpg", all.images[0].filename);

    // Two at a time: the twins of one size split across pages, none twice, none left out.
    var seen: u32 = 0;
    var after: []const u8 = "";
    var pages: u32 = 0;

    while (pages < 4) : (pages += 1) {
        const page = try images(&admin, &Grant.allow_all, after, 2);

        for (page.images) |image| {
            try std.testing.expectEqualStrings(order[seen], image.id);
            seen += 1;
        }

        if (page.next.len == 0) {
            break;
        }

        after = page.next;
    }

    try std.testing.expectEqual(order.len, seen);
    try std.testing.expectError(error.Invalid, SDK.dispatch(
        &admin,
        LargeImages,
        .{
            .after = "not a cursor",
        },
    ));

    var editor = harness.ctx(.{
        .user = .{
            .id = "u_ed",
            .roles = &.{"editor"},
        },
    });
    try std.testing.expectError(error.Denied, SDK.dispatch(
        &editor,
        LargeImages,
        .{},
    ));
}
