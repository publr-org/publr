//! `/media/<key>`: a library file, as uploaded or resized. `?w=` and `?h=` resize (never
//! larger), with both `?fit=cover` scales before it crops (else it crops at full size)
//! around the focal point (`?fp=x,y`, else the file's own), `?q=` sets the quality; a
//! browser that takes WebP gets WebP. Every image type but SVG is resized; an SVG, and a file
//! no copy of which would be smaller, comes as it is. `?download=1` saves the file instead of
//! opening it.
//! Copies are cached beside the originals where the files are on disk. A public file is
//! cached by browsers for good (its key never names other bytes); a private one only
//! reaches signed-in users and is never stored.

const std = @import("std");
const http = @import("../lib/http.zig");
const files_module = @import("../lib/files.zig");
const image = @import("../lib/image.zig");
const Project = @import("../server/project.zig").Project;
const identity = @import("rest/identity.zig");
const registry = @import("../server/registry.zig");
const media = @import("../operations/media.zig");
const ranges = @import("apps/media.zig");

pub const prefix = "/media/";
pub const routes_count: u32 = 1;
pub const upload_path = "/media/upload";
const side_requested_max: u32 = 4096;

pub fn register(router: *http.Router) void {
    std.debug.assert(router.routes_len < router.routes.len - routes_count);

    const before = router.routes_len;

    router.get(prefix ++ "*", &serve);
    router.stream(.post, upload_path, &upload.stream);

    std.debug.assert(router.routes_len == before + routes_count);
}

pub const upload = @import("media/upload.zig");

const site_door = @import("apps/site_door.zig");

/// A file of a site not open to everyone: never in a shared cache, whatever it is.
fn kept_private(response: *http.Response) void {
    std.debug.assert(response.headers_len <= 64);

    site_door.keep_private(response) catch |err| {
        std.log.warn("site access: file not kept private: {t}", .{err});
    };
}

/// An answer that is no file is kept nowhere: its bytes may come back under the same address.
fn refused_kept_nowhere(response: *http.Response) void {
    std.debug.assert(response.headers_len <= 64);

    if (@backingInt(response.status) < 400) {
        return;
    }

    // Dropped error: said; replacing a header that is there cannot fail.
    response.set_header("Cache-Control", "no-store") catch |err| {
        std.log.warn("media: a refusal may be kept by a cache: {t}", .{err});
    };
}

fn serve(request: *http.Request, response: *http.Response, ctx: *http.Context) anyerror!void {
    std.debug.assert(std.mem.startsWith(u8, request.path(), prefix));
    std.debug.assert(ctx.user_data != null);

    const project = Project.of(ctx);
    const key = request.path()[prefix.len..];

    if (!files_module.valid_key(key)) {
        return response.text(.not_found, "Not Found");
    }

    const door = try site_door.door(project, ctx.arena, request, response);

    if (door == .answered) {
        return;
    }

    defer if (door == .private) kept_private(response);
    defer refused_kept_nowhere(response);

    const files = project.files orelse return response.text(.service_unavailable, "No files");
    const who = try identity.identify(request, ctx.arena, project);
    var sdk_ctx = identity.context(project, ctx.arena, who.caller);
    const facts = registry.SDK.dispatch(&sdk_ctx, media.File, .{
        .key = key,
        .holder = request.header("publr-holder") orelse "",
    }) catch |err| {
        return switch (err) {
            error.NotFound, error.Invalid => response.text(.not_found, "Not Found"),
            else => err,
        };
    };
    // A sealed file is never resized or cut: no copy of it is kept in clear.
    if (facts.vault.len > 0) {
        return sealed(request, response, ctx, &sdk_ctx, files, key, facts);
    }

    const asked = params_of(ctx.arena, request.query(), facts) catch {
        return response.text(.bad_request, "Bad size");
    };
    const sized = asked != null and image.processable(facts.mime_type);
    const format = image.negotiate(request.header("accept"), facts.mime_type);
    var suffix_buffer: [image.suffix_len_max]u8 = undefined;
    const suffix = if (sized)
        image.cache_suffix(&suffix_buffer, asked.?, format, facts.mime_type)
    else
        "";
    // Without one, all that was asked (`?q=90`) is what the file is already.
    const resized = suffix.len > 0;
    const etag = try std.fmt.allocPrint(ctx.arena, "\"{s}{s}\"", .{ facts.hash, suffix });

    try headers(response, facts.private, etag, resized);

    if (try disposition_of(ctx.arena, request.query(), key)) |value| {
        try response.set_header("Content-Disposition", value);
    }

    try sandboxed(response, facts.mime_type);

    if (matches_etag(request.header("if-none-match"), etag)) {
        return response.set_body(.not_modified, facts.mime_type, "");
    }

    if (!resized) {
        if (request.header("range")) |range| {
            return ranged(response, ctx, files, key, facts, range);
        }

        return original(response, ctx, files, key, facts.mime_type);
    }

    var params = asked.?;

    params.format = format;
    params.or_original = true;

    try smaller(response, ctx, files, key, facts.mime_type, params, suffix);
}

/// The resized copy, or the file as it is where that answers.
fn smaller(
    response: *http.Response,
    ctx: *http.Context,
    files: files_module.Files,
    key: []const u8,
    mime_type: []const u8,
    params: image.Params,
    suffix: []const u8,
) !void {
    std.debug.assert(suffix.len > 0);
    std.debug.assert(image.processable(mime_type));

    const made = media.read.copy(ctx.arena, files, key, params, .{
        .suffix = suffix,
        .bytes_max = @min(ctx.options.response_bytes_max - 4096, files_module.bytes_max),
    }) catch |err| {
        return switch (err) {
            error.OutOfMemory => err,
            error.Needed, error.Storage => response.text(.service_unavailable, "Unavailable"),
            error.NotFound => response.text(.not_found, "Not Found"),
            error.TooLarge => response.text(.payload_too_large, "Too large to resize"),
            else => response.text(.unprocessable_content, "Not an image this can resize"),
        };
    };

    const copy = made orelse return original(response, ctx, files, key, mime_type);

    try response.set_body(.ok, copy.mime_type, copy.bytes);
}

fn headers(response: *http.Response, private: bool, etag: []const u8, resized: bool) !void {
    std.debug.assert(etag.len > 2);
    std.debug.assert(!resized or etag.len > 66);

    const cache = if (private) "private, no-store" else "public, max-age=31536000, immutable";

    try response.set_header("Cache-Control", cache);
    try response.set_header("ETag", etag);

    // Only a resized copy differs by what the browser takes; the file as uploaded is one answer,
    // which a cache in between keeps once.
    if (resized) {
        try response.set_header("Vary", "Accept");
    }

    try response.set_header("Accept-Ranges", "bytes");
}

/// `?download=1`: a plain link that saves the file, under its own name. A link's `download`
/// attribute would do it too, but such a request skips a browser build's worker.
fn disposition_of(arena: std.mem.Allocator, query: []const u8, key: []const u8) !?[]const u8 {
    std.debug.assert(files_module.valid_key(key));

    if (http.Form.query_param(arena, query, "download") == null) {
        return null;
    }

    const name = std.fs.path.basename(key);

    std.debug.assert(std.mem.indexOfScalar(u8, name, '"') == null);

    return try std.fmt.allocPrint(arena, "attachment; filename=\"{s}\"", .{name});
}

test "disposition_of: saved under its own name only when asked" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const key = "2026/10/sheet-e04c8c.pdf";

    try std.testing.expectEqualStrings(
        "attachment; filename=\"sheet-e04c8c.pdf\"",
        (try disposition_of(arena, "download=1", key)).?,
    );
    try std.testing.expect(try disposition_of(arena, "w=480", key) == null);
    try std.testing.expect(try disposition_of(arena, "", key) == null);
}

fn matches_etag(header: ?[]const u8, etag: []const u8) bool {
    std.debug.assert(etag.len > 2);

    const sent = header orelse return false;

    std.debug.assert(sent.len <= 8 << 10);

    var tags = std.mem.splitScalar(u8, sent, ',');

    while (tags.next()) |tag| {
        const trimmed = std.mem.trim(u8, tag, " ");
        const weak = std.mem.cutPrefix(u8, trimmed, "W/") orelse trimmed;

        if (std.mem.eql(u8, weak, etag) or std.mem.eql(u8, trimmed, "*")) {
            return true;
        }
    }

    return false;
}

/// A file opened on its own must not run what it carries: an SVG's script, a text file a
/// browser takes for a page. A PDF keeps its viewer, which a sandbox would block.
fn sandboxed(response: *http.Response, mime_type: []const u8) !void {
    std.debug.assert(mime_type.len > 0);
    std.debug.assert(response.headers_len <= 64);

    if (!std.mem.eql(u8, mime_type, "application/pdf")) {
        try response.set_header(
            "Content-Security-Policy",
            "default-src 'none'; img-src 'self' data:; media-src 'self'; " ++
                "style-src 'unsafe-inline'; sandbox",
        );
    }
}

/// A file sealed in a vault: opened here when the site holds a key (the reader may read it,
/// `media.file` said so), else sent sealed for the holder's device to open.
fn sealed(
    request: *http.Request,
    response: *http.Response,
    ctx: *http.Context,
    sdk_ctx: *@import("../sdk.zig").Ctx,
    files: files_module.Files,
    key: []const u8,
    facts: media.File.Out,
) !void {
    std.debug.assert(facts.vault.len > 0);
    std.debug.assert(files_module.valid_key(key));

    try response.set_header("Cache-Control", "private, no-store");
    try response.set_header("X-Content-Type-Options", "nosniff");

    const room = ctx.options.response_bytes_max - 4096;
    const limit: u32 = @min(room, files_module.bytes_max);
    const bytes = files.read(ctx.arena, .files, key, limit) catch |err| {
        return switch (err) {
            error.Needed, error.Storage => response.text(.service_unavailable, "Unavailable"),
            error.TooLarge => response.text(.payload_too_large, "Too large to serve whole"),
            else => response.text(.not_found, "Not Found"),
        };
    };

    if (facts.on_device) {
        return response.set_body(.ok, "application/octet-stream", bytes);
    }

    const opened = media.vaulted.open(sdk_ctx, facts.vault, bytes) catch {
        return response.text(.service_unavailable, "This file does not open");
    };

    if (try disposition_of(ctx.arena, request.query(), key)) |value| {
        try response.set_header("Content-Disposition", value);
    }

    try sandboxed(response, facts.mime_type);
    try response.set_body(.ok, facts.mime_type, opened);
}

/// The file as uploaded, when it fits one response.
pub fn original(
    response: *http.Response,
    ctx: *http.Context,
    files: files_module.Files,
    key: []const u8,
    mime_type: []const u8,
) !void {
    std.debug.assert(files_module.valid_key(key));
    std.debug.assert(mime_type.len > 0);

    const room = ctx.options.response_bytes_max - 4096;
    const limit: u32 = @min(room, files_module.bytes_max);
    const bytes = files.read(ctx.arena, .files, key, limit) catch |err| {
        return switch (err) {
            error.Needed, error.Storage => response.text(.service_unavailable, "Unavailable"),
            error.TooLarge => response.text(.payload_too_large, "Too large to serve whole"),
            else => response.text(.not_found, "Not Found"),
        };
    };

    try response.set_body(.ok, mime_type, bytes);
}

/// The part of the file a `Range` asks for, at most a response's worth: how a browser plays
/// a video, and how any file larger than one response is read.
fn ranged(
    response: *http.Response,
    ctx: *http.Context,
    files: files_module.Files,
    key: []const u8,
    facts: media.File.Out,
    header: []const u8,
) !void {
    std.debug.assert(files_module.valid_key(key));
    std.debug.assert(header.len <= 8 << 10);

    const room = ctx.options.response_bytes_max - 4096;
    const selected = ranges.parse_range(header, facts.size, room) orelse {
        const value = try std.fmt.allocPrint(ctx.arena, "bytes */{d}", .{facts.size});

        try response.set_header("Content-Range", value);
        return response.text(.range_not_satisfiable, "Range Not Satisfiable");
    };
    const buffer = try ctx.arena.alloc(u8, @intCast(selected.end - selected.start + 1));
    const bytes = files.read_range(.files, key, selected.start, buffer) catch |err| {
        return switch (err) {
            error.Needed, error.Storage => response.text(.service_unavailable, "Unavailable"),
            else => response.text(.not_found, "Not Found"),
        };
    };
    const value = try std.fmt.allocPrint(ctx.arena, "bytes {d}-{d}/{d}", .{
        selected.start, selected.start + bytes.len -| 1, facts.size,
    });

    try response.set_header("Content-Range", value);
    try response.set_body(.partial_content, facts.mime_type, bytes);
}

/// What the query asks of the image; null when it asks for the file as it is.
fn params_of(
    arena: std.mem.Allocator,
    query: []const u8,
    facts: media.File.Out,
) !?image.Params {
    std.debug.assert(query.len <= 64 << 10);
    std.debug.assert(facts.focal_x <= 100 and facts.focal_y <= 100);

    const width = try side_of(http.Form.query_param(arena, query, "w"));
    const height = try side_of(http.Form.query_param(arena, query, "h"));
    const quality = http.Form.query_param(arena, query, "q");

    if (width == null and height == null and quality == null) {
        return null;
    }

    var params: image.Params = .{
        .width = width,
        .height = height,
        .focal_x = facts.focal_x,
        .focal_y = facts.focal_y,
    };

    if (quality) |text| {
        params.quality = std.fmt.parseInt(u8, text, 10) catch return error.Invalid;

        if (params.quality < 1 or params.quality > 100) {
            return error.Invalid;
        }
    }

    if (http.Form.query_param(arena, query, "fit")) |fit| {
        params.fit = std.meta.stringToEnum(image.Fit, fit) orelse return error.Invalid;
    }

    if (http.Form.query_param(arena, query, "fp")) |focal| {
        try focal_of(focal, &params);
    }

    return params;
}

fn side_of(text: ?[]const u8) !?u32 {
    std.debug.assert(side_requested_max > 0);

    const given = text orelse return null;
    const side = std.fmt.parseInt(u32, given, 10) catch return error.Invalid;

    if (side == 0 or side > side_requested_max) {
        return error.Invalid;
    }

    return side;
}

fn focal_of(text: []const u8, params: *image.Params) !void {
    std.debug.assert(text.len > 0);
    std.debug.assert(params.quality > 0);

    const comma = std.mem.indexOfScalar(u8, text, ',') orelse return error.Invalid;
    const across = std.fmt.parseInt(u8, text[0..comma], 10) catch return error.Invalid;
    const down = std.fmt.parseInt(u8, text[comma + 1 ..], 10) catch return error.Invalid;

    if (across > 100 or down > 100) {
        return error.Invalid;
    }

    params.focal_x = across;
    params.focal_y = down;
}

test "matches_etag: exact, weak, listed, any" {
    try std.testing.expect(matches_etag("\"abc\"", "\"abc\""));
    try std.testing.expect(matches_etag("W/\"abc\"", "\"abc\""));
    try std.testing.expect(matches_etag("\"x\", \"abc\"", "\"abc\""));
    try std.testing.expect(matches_etag("*", "\"abc\""));
    try std.testing.expect(!matches_etag("\"abd\"", "\"abc\""));
    try std.testing.expect(!matches_etag(null, "\"abc\""));
}

test "side_of and focal_of: bounded numbers only" {
    var params: image.Params = .{};

    try std.testing.expectEqual(@as(?u32, 400), try side_of("400"));
    try std.testing.expectEqual(@as(?u32, null), try side_of(null));
    try std.testing.expectError(error.Invalid, side_of("0"));
    try std.testing.expectError(error.Invalid, side_of("99999"));
    try std.testing.expectError(error.Invalid, side_of("-1"));
    try focal_of("30,70", &params);
    try std.testing.expectEqual(@as(u8, 70), params.focal_y);
    try std.testing.expectError(error.Invalid, focal_of("30", &params));
    try std.testing.expectError(error.Invalid, focal_of("101,0", &params));
}

test {
    _ = @import("media/resized_test.zig");
}
