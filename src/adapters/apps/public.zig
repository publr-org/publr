//! An app's `public/` files, at their own paths under its mount: `public/robots.txt` is
//! `<mount>/robots.txt`. They bypass compilation, fingerprints and the page dependency
//! index. Every build copies them to the root of the app's build folder, so the folder
//! deploys as it is; `serve` answers them from `public/` itself.
const std = @import("std");
const http = @import("../../lib/http.zig");
const report = @import("../../lib/report.zig");
const apps_adapter = @import("../apps.zig");
const state = @import("state.zig");
const media = @import("media.zig");
const pages = @import("pages.zig");
const artifacts = @import("artifacts.zig");
const assets = @import("assets.zig");
const kept_fonts = @import("kept_fonts.zig");
const page_types = @import("../../template/page_types.zig");

const Request = http.Request;
const Response = http.Response;
const HttpContext = http.Context;

const entries_max: u32 = 65_536;
const manifest_bytes_max: u32 = 16 << 20;

/// The public files the last build copied, one path per line, in the build folder: the
/// next build removes what left `public/` without touching the pages beside them.
pub const manifest_name = ".publr-public";

pub const Summary = struct {
    files: u32 = 0,
    bytes: u64 = 0,
};

/// Copies `public/` to the root of the build folder, refusing a path the build writes
/// itself, and removes what an earlier build copied that is gone from `public/`.
pub fn sync(app: *const state.App) !Summary {
    std.debug.assert(app.output != null);
    std.debug.assert(app.spec.folder.len > 0);

    var arena_state = std.heap.ArenaAllocator.init(app.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const public_dir = try app.public_dir(arena);
    const target = app.output.?;
    const written = try page_files(app, arena);
    const source = std.Io.Dir.cwd().openDir(app.io, public_dir, .{
        .iterate = true,
    }) catch |err| switch (err) {
        error.FileNotFound => {
            try remove_gone(arena, app.io, target, &.{}, written);
            return .{};
        },
        else => return err,
    };
    defer source.close(app.io);

    try copy_kept(app, arena, public_dir);

    return copy_files(arena, app.io, source, target, written, .{
        .app = app.spec.name,
        .reason = app.options.diagnostic,
    });
}

/// Whose files are copied, and where to say why one is refused.
const CopyOptions = struct {
    app: []const u8 = "",
    reason: ?*report.Reason = null,
};

/// The files the app's pages of another type than HTML are written as: `feed.xml` for
/// `content/feed.xml.publr`. A public file there would hide the page.
fn page_files(app: *const state.App, arena: std.mem.Allocator) ![]const []const u8 {
    std.debug.assert(app.spec.name.len > 0);
    std.debug.assert(app.output != null);

    const program = app.program orelse return &.{};
    var found: std.ArrayList([]const u8) = .empty;

    for (program.routes) |route| {
        if (route.kind != .static or page_types.is_html(page_types.of_pattern(route.pattern))) {
            continue;
        }

        try found.append(arena, try artifacts.page_path(arena, route.pattern));
    }

    return found.items;
}

fn copy_files(
    arena: std.mem.Allocator,
    io: std.Io,
    source: std.Io.Dir,
    target: std.Io.Dir,
    written: []const []const u8,
    options: CopyOptions,
) !Summary {
    std.debug.assert(source.handle != target.handle);
    std.debug.assert(entries_max > 0);

    var walker = try source.walk(arena);
    defer walker.deinit();
    var copied: std.ArrayList([]const u8) = .empty;
    var summary: Summary = .{};
    var visited: u32 = 0;

    while (try walker.next(io)) |entry| {
        visited += 1;

        if (visited > entries_max) {
            return error.TooManyPublicFiles;
        }

        if (entry.kind != .file or hidden(entry.path) or is_stylesheet_input(entry.path)) {
            continue;
        }

        if (reserved(entry.path) or contains(written, entry.path)) {
            if (options.reason) |reason| {
                reason.set("[{s}] public/{s}: the build writes this file itself. Remove " ++
                    "yours, or give it another name", .{ options.app, entry.path });
            }

            return error.ReservedPublicFile;
        }

        try source.copyFile(entry.path, target, entry.path, io, .{
            .make_path = true,
        });
        const file = try source.openFile(io, entry.path, .{});
        defer file.close(io);

        summary.files += 1;
        summary.bytes += (try file.stat(io)).size;
        try copied.append(arena, try arena.dupe(u8, entry.path));
    }

    try remove_gone(arena, io, target, copied.items, written);

    std.debug.assert(summary.files == copied.items.len);

    return summary;
}

/// Deletes what the last manifest lists and `copied` does not, then records `copied`.
fn remove_gone(
    arena: std.mem.Allocator,
    io: std.Io,
    target: std.Io.Dir,
    copied: []const []const u8,
    written: []const []const u8,
) !void {
    std.debug.assert(copied.len <= entries_max);
    std.debug.assert(manifest_name[0] == '.');

    const limit: std.Io.Limit = .limited(manifest_bytes_max);
    const read = target.readFileAlloc(io, manifest_name, arena, limit);
    const previous = read catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    var lines = std.mem.tokenizeScalar(u8, previous, '\n');

    while (lines.next()) |path| {
        const page = contains(written, path);

        if (contains(copied, path) or reserved(path) or hidden(path) or page) {
            continue;
        }

        target.deleteFile(io, path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    var listing: std.Io.Writer.Allocating = .init(arena);

    for (copied) |path| {
        try listing.writer.print("{s}\n", .{path});
    }

    try target.writeFile(io, .{
        .sub_path = manifest_name,
        .data = listing.written(),
    });
}

/// Answers `inside`, a path inside the app, with its public file, or with the build's
/// `sitemap.xml`; false when there is neither, for the caller's not-found.
pub fn serve(
    app: *const state.App,
    inside: []const u8,
    request: *Request,
    response: *Response,
    ctx: *HttpContext,
) !bool {
    std.debug.assert(inside.len > 0 and inside[0] == '/');
    std.debug.assert(request.method() == .get or request.method() == .head);

    const path = inside[1..];
    const browser = @import("builtin").target.cpu.arch == .wasm32;

    if (!browser and std.mem.eql(u8, path, "sitemap.xml") and app.output != null) {
        const built = try std.fmt.allocPrint(ctx.arena, "{s}/{s}", .{
            app.options.output_dir,
            app.spec.name,
        });

        return serve_from(app, built, inside, request, response, ctx);
    }

    if (path.len == 0 or hidden(path) or reserved(path) or is_stylesheet_input(path)) {
        return false;
    }

    const root = try app.public_dir(ctx.arena);

    // The browser build reads `public/` from its files whole; a range is a server's.
    if (!browser and request.header("Range") != null) {
        return serve_range(app, root, path, request, response, ctx);
    }

    return serve_from(app, root, inside, request, response, ctx);
}

/// Answers an address that carries a font's hash (`kept_fonts.zig`): while the font is what the
/// address says, kept a year. A page built before the font changed still finds it: the font as
/// it is now, kept by nobody.
pub fn serve_kept(
    app: *const state.App,
    inside: []const u8,
    request: *Request,
    response: *Response,
    ctx: *HttpContext,
) !void {
    std.debug.assert(std.mem.startsWith(u8, inside, kept_fonts.prefix));

    const font = kept_fonts.asked(inside);

    if (font == null or (request.method() != .get and request.method() != .head)) {
        return response.text(.not_found, "Not Found");
    }

    const root = try app.public_dir(ctx.arena);
    const path = try std.fmt.allocPrint(ctx.arena, "/{s}", .{font.?.path});
    const bytes_max = ctx.options.response_bytes_max;

    switch (try read_file(app, root, path, response, ctx.arena, bytes_max)) {
        .served => {},
        .not_found => return response.text(.not_found, "Not Found"),
        .too_large => return response.text(.internal_server_error, "file exceeds response cap"),
    }

    // A font past one response is sent from disk, unread: served, but not kept a year.
    const whole = response.file == null;
    const hash = kept_fonts.hash_of(response.body);

    if (whole and std.mem.eql(u8, &hash, &font.?.hash)) {
        try apps_adapter.serve(response, app, .memory, .{
            .max_age = assets.immutable_max_age,
        });
    } else {
        try apps_adapter.serve(response, app, .render, .{});
    }

    try response.set_header("X-Publr-Served", "file");
}

/// The app's fonts written where its built pages name them, for a folder that is deployed as
/// it is.
fn copy_kept(app: *const state.App, arena: std.mem.Allocator, public_dir: []const u8) !void {
    std.debug.assert(app.output != null);

    for (app.fonts) |font| {
        const from = try std.fs.path.join(arena, &.{ public_dir, font.path });
        const to = try std.fmt.allocPrint(arena, "{s}{s}/{s}", .{
            kept_fonts.prefix[1..],
            &font.hash,
            font.path,
        });

        std.Io.Dir.cwd().copyFile(from, app.output.?, to, app.io, .{
            .make_path = true,
        }) catch |err| switch (err) {
            // Gone since the app was loaded: its plain address is gone too.
            error.FileNotFound => {},
            else => return err,
        };
    }
}

/// A public file is kept as long as a built page, and revalidated by its `ETag` after.
fn serve_from(
    app: *const state.App,
    root: []const u8,
    inside: []const u8,
    request: *const Request,
    response: *Response,
    ctx: *HttpContext,
) !bool {
    std.debug.assert(root.len > 0);
    std.debug.assert(inside[0] == '/');

    const bytes_max = ctx.options.response_bytes_max;

    switch (try read_file(app, root, inside, response, ctx.arena, bytes_max)) {
        .served => {
            try apps_adapter.edge.tag(response, app, ctx.arena, inside);

            const cache: apps_adapter.Cache = .{
                .max_age = pages.page_max_age,
            };

            try apps_adapter.serve(response, app, .file, cache);
            _ = try apps_adapter.unchanged(request, response, try tagged_bytes(app, response));
        },
        .not_found => return false,
        .too_large => try response.text(.internal_server_error, "file exceeds response cap"),
    }

    return true;
}

/// A file under `root` as the response's body, read the way this build reads files.
fn read_file(
    app: *const state.App,
    root: []const u8,
    inside: []const u8,
    response: *Response,
    arena: std.mem.Allocator,
    bytes_max: u32,
) !Found {
    std.debug.assert(root.len > 0);
    std.debug.assert(inside[0] == '/');

    if (@import("builtin").target.cpu.arch == .wasm32) {
        return read_whole(app, root, inside, response, arena, bytes_max);
    }

    return switch (try http.static.serve_file(root, inside, response, arena, bytes_max)) {
        .served => .served,
        .not_found => .not_found,
    };
}

const Found = enum { served, not_found, too_large };

/// What a public file's `ETag` is made of: its bytes when it was read whole, else, sent
/// from disk, its size and when it last changed.
fn tagged_bytes(app: *const state.App, response: *const Response) ![]const u8 {
    std.debug.assert(response.status == .ok);

    const sent = response.file orelse return response.body;

    std.debug.assert(response.body.len == 0);

    const file: std.Io.File = .{
        .handle = sent.handle,
        .flags = .{
            .nonblocking = false,
        },
    };
    const stat = try file.stat(app.io);
    const facts = try response.arena.create([2]i128);

    facts.* = .{ stat.size, stat.mtime.nanoseconds };

    return std.mem.asBytes(facts);
}

/// The browser build's way to a file: its folder is WASI's, read whole, with no server's
/// file descriptors. Dot segments never get here (`hidden`).
fn read_whole(
    app: *const state.App,
    root: []const u8,
    inside: []const u8,
    response: *Response,
    arena: std.mem.Allocator,
    bytes_max: u32,
) !Found {
    std.debug.assert(inside.len > 1 and inside[0] == '/');
    std.debug.assert(!hidden(inside[1..]));

    const full = try std.fs.path.join(arena, &.{ root, inside[1..] });
    const limit: std.Io.Limit = .limited(bytes_max);
    const bytes = std.Io.Dir.cwd().readFileAlloc(app.io, full, arena, limit) catch |err| {
        return switch (err) {
            error.StreamTooLong => .too_large,
            error.OutOfMemory => error.OutOfMemory,
            else => .not_found,
        };
    };

    try response.set_body(.ok, http.static.content_type(inside), bytes);

    // As the server does: a stored SVG is never a document its scripts run in.
    if (std.mem.endsWith(u8, inside, ".svg")) {
        try response.set_header("Content-Disposition", "attachment");
    }

    return .served;
}

fn serve_range(
    app: *const state.App,
    root: []const u8,
    path: []const u8,
    request: *Request,
    response: *Response,
    ctx: *HttpContext,
) !bool {
    std.debug.assert(!hidden(path));
    std.debug.assert(request.header("Range") != null);

    const full = try std.fs.path.join(ctx.arena, &.{ root, path });
    const stat = std.Io.Dir.cwd().statFile(app.io, full, .{}) catch return false;

    if (stat.kind != .file) {
        return false;
    }

    try media.serve(request, response, ctx, app, root, path);

    return true;
}

/// What the build writes at the folder's root itself: generated assets, islands, pages,
/// the 404 page and the sitemap.
pub fn reserved(path: []const u8) bool {
    std.debug.assert(path.len > 0);
    std.debug.assert(path[0] != '/');

    const top = path[0 .. std.mem.indexOfScalar(u8, path, '/') orelse path.len];
    const cut = std.mem.lastIndexOfScalar(u8, path, '/');
    const basename = if (cut) |slash| path[slash + 1 ..] else path;
    const page = std.mem.eql(u8, basename, "index.html");

    return page or std.mem.eql(u8, top, "_app") or std.mem.eql(u8, top, "_islands") or
        std.mem.eql(u8, path, "404.html") or std.mem.eql(u8, path, "sitemap.xml");
}

/// `public/style.css` feeds the compiled stylesheet and is never a file of its own.
fn is_stylesheet_input(path: []const u8) bool {
    std.debug.assert(path.len > 0);
    std.debug.assert(path[0] != '/');

    return std.mem.eql(u8, path, "style.css");
}

fn hidden(path: []const u8) bool {
    std.debug.assert(path.len > 0);
    std.debug.assert(path[0] != '/');

    return path[0] == '.' or std.mem.indexOf(u8, path, "/.") != null;
}

fn contains(paths: []const []const u8, wanted: []const u8) bool {
    std.debug.assert(wanted.len > 0);
    std.debug.assert(paths.len <= entries_max);

    for (paths) |path| {
        if (std.mem.eql(u8, path, wanted)) {
            return true;
        }
    }

    return false;
}

test "public files copy to the build's root, and only what left public/ is removed" {
    const io = std.testing.io;
    var source = std.testing.tmpDir(.{
        .iterate = true,
    });
    defer source.cleanup();
    var target = std.testing.tmpDir(.{
        .iterate = true,
    });
    defer target.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try source.dir.createDir(io, "images", .default_dir);
    try source.dir.writeFile(io, .{
        .sub_path = "images/logo.svg",
        .data = "first",
    });
    try source.dir.writeFile(io, .{
        .sub_path = "robots.txt",
        .data = "User-agent: *",
    });
    try source.dir.writeFile(io, .{
        .sub_path = "style.css",
        .data = "a{}",
    });
    try target.dir.writeFile(io, .{
        .sub_path = "index.html",
        .data = "<p>page</p>",
    });

    const first = try copy_files(arena, io, source.dir, target.dir, &.{}, .{});
    try std.testing.expectEqual(@as(u32, 2), first.files);
    const robots = try target.dir.readFileAlloc(io, "robots.txt", arena, .limited(100));
    try std.testing.expectEqualStrings("User-agent: *", robots);
    try std.testing.expectError(error.FileNotFound, target.dir.access(io, "style.css", .{}));

    try source.dir.writeFile(io, .{
        .sub_path = "images/logo.svg",
        .data = "replacement",
    });
    try source.dir.deleteFile(io, "robots.txt");
    _ = try copy_files(arena, io, source.dir, target.dir, &.{}, .{});
    const logo = try target.dir.readFileAlloc(io, "images/logo.svg", arena, .limited(100));
    try std.testing.expectEqualStrings("replacement", logo);
    try std.testing.expectError(error.FileNotFound, target.dir.access(io, "robots.txt", .{}));
    try target.dir.access(io, "index.html", .{});

    // A public file where a feed page is written would hide it: refused. Once it leaves
    // `public/`, the page the build wrote there stays.
    const written: []const []const u8 = &.{"feed.xml"};

    try source.dir.writeFile(io, .{
        .sub_path = "feed.xml",
        .data = "<rss>public</rss>",
    });
    _ = try copy_files(arena, io, source.dir, target.dir, &.{}, .{});
    var reason: report.Reason = .{};
    const refused = copy_files(arena, io, source.dir, target.dir, written, .{
        .app = "www",
        .reason = &reason,
    });
    try std.testing.expectError(error.ReservedPublicFile, refused);
    try std.testing.expect(std.mem.startsWith(u8, reason.text(), "[www] public/feed.xml: "));

    try source.dir.deleteFile(io, "feed.xml");
    try target.dir.writeFile(io, .{
        .sub_path = "feed.xml",
        .data = "<rss>built</rss>",
    });
    _ = try copy_files(arena, io, source.dir, target.dir, written, .{});
    const feed = try target.dir.readFileAlloc(io, "feed.xml", arena, .limited(100));
    try std.testing.expectEqualStrings("<rss>built</rss>", feed);
}

test "a public file may not take a path the build writes itself" {
    try std.testing.expect(reserved("index.html"));
    try std.testing.expect(reserved("docs/index.html"));
    try std.testing.expect(reserved("404.html"));
    try std.testing.expect(reserved("sitemap.xml"));
    try std.testing.expect(reserved("_app/logo.svg"));
    try std.testing.expect(reserved("_islands/nav.html"));
    try std.testing.expect(!reserved("favicon.ico"));
    try std.testing.expect(!reserved("about.html"));
    try std.testing.expect(!reserved("assets/_app.svg"));
}
