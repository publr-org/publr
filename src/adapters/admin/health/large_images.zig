//! Settings › Health › Large images: the images in the media library of 10 MiB or more,
//! largest first, each opening its page in the library, a page at a time.
const std = @import("std");
const admin = @import("../../admin.zig");
const registry = @import("../../../server/registry.zig");
const model = @import("../../../model.zig");
const page_tabs = @import("../page_tabs.zig");
const explorer = @import("../media/explorer.zig");
const large_images = @import("../../../operations/health/large_images.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const Session = admin.Session;
const views = admin.views;
const back = "/admin/health";
const path = "/admin/health/large-images";

const Shown = views.HealthLargeImages.ImagesItem;

pub fn page(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const after = admin.query_param(&session, "after") orelse "";
    const listed = registry.SDK.dispatch(
        &session.ctx,
        large_images.LargeImages,
        .{
            .after = after,
        },
    ) catch |err| {
        return admin.fail(&session, err, back);
    };
    const arena = session.arena;
    const shown = try arena.alloc(Shown, listed.images.len);

    for (listed.images, shown) |image, *item| {
        item.* = .{
            .filename = image.filename,
            .href = try href_of(arena, image),
            .size = try explorer.size_text(arena, image.size),
            .dimensions = if (image.width != null and image.height != null)
                try std.fmt.allocPrint(arena, "{d} × {d}", .{ image.width.?, image.height.? })
            else
                "",
        };
    }

    const next_href = if (listed.next.len == 0)
        ""
    else
        try std.fmt.allocPrint(arena, "{s}?after={s}", .{ path, listed.next });

    try admin.screen(&session, .ok, views.HealthLargeImages, .{
        .tabs = try page_tabs.of(
            views.HealthLargeImages.TabsItem,
            &page_tabs.health,
            &session,
            path,
        ),
        .images = shown,
        .next_href = next_href,
    }, .{});
}

/// The file's page: the library's own at `/admin/media/<id>`, a plugin's media type's
/// under its own handle.
fn href_of(arena: std.mem.Allocator, image: large_images.Image) Error![]const u8 {
    std.debug.assert(image.id.len > 0);
    std.debug.assert(image.type.len > 0);

    if (model.media.is_library(image.type)) {
        return std.fmt.allocPrint(arena, "/admin/media/{s}", .{image.id});
    }

    return std.fmt.allocPrint(arena, "/admin/media/types/{s}/{s}", .{ image.type, image.id });
}

test "Health › Large images: the large image with its size, a link to its page, no small one" {
    const sdk = @import("../../../sdk.zig");
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var flow: admin.Flow = .{
        .inner = undefined,
    };
    flow.inner.init(.{
        .connection = &harness.fixture.connection,
        .auth = &harness.auth,
        .io = std.testing.io,
    }, arena);

    var system = harness.ctx(.system);
    try registry.SDK.bootstrap(&system);
    const setup_body = "email=ada%40example.com&display_name=Ada&password=correct+horse+battery";
    _ = try flow.call("POST", "/admin/setup", setup_body);

    const empty = try flow.call("GET", path, "");

    try std.testing.expectEqual(.ok, empty.status);
    try std.testing.expect(std.mem.indexOf(u8, empty.body, "No large images") != null);

    const connection = &harness.fixture.connection;

    try large_images.fixture.add(connection, .{
        .record = "m_big",
        .filename = "harbour.jpg",
        .mime_type = "image/jpeg",
        .size = 36_909_875,
    });
    try large_images.fixture.add(connection, .{
        .record = "m_small",
        .filename = "pebble.jpg",
        .mime_type = "image/jpeg",
        .size = 1 << 20,
    });

    const listed = try flow.call("GET", path, "");

    try std.testing.expectEqual(.ok, listed.status);
    try std.testing.expect(std.mem.indexOf(u8, listed.body, "harbour.jpg") != null);
    try std.testing.expect(std.mem.indexOf(u8, listed.body, "/admin/media/m_big") != null);
    try std.testing.expect(std.mem.indexOf(u8, listed.body, "35.2 MB") != null);
    try std.testing.expect(std.mem.indexOf(u8, listed.body, "6000 × 4000") != null);
    try std.testing.expect(std.mem.indexOf(u8, listed.body, "pebble.jpg") == null);
    try std.testing.expect(std.mem.indexOf(u8, listed.body, "Large images") != null);
}
