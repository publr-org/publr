//! A project served under a path (`/environments/dev`, the path of `--url`): requests arrive
//! with it taken off (the HTTP layer strips it), and every address a response sends back
//! gets it here, at the very end: redirects (`Location`, and `Publr-Location`, which the
//! admin's scripts follow) and the paths cookies are kept for. Pages write theirs as they
//! render. A path that carries the base already is left alone.
const std = @import("std");
const http = @import("../lib/http.zig");
const model_app = @import("../model/app.zig");
const Project = @import("project.zig").Project;

const Request = http.Request;
const Response = http.Response;
const Context = http.Context;

const address_headers = [_][]const u8{ "Location", "Publr-Location" };
const cookie_path = "Path=";
/// A branch is served under `/branches/<name>`, and every cookie it sets is kept for that path
/// alone: each branch adds its own to the browser's cookies for the site's host, and a branch
/// merged or let go never takes its back. They last no longer than this, so a host that saw
/// many branches does not go on holding theirs.
const branches_base = "/branches/";
const branch_cookie_age_max_s: u32 = 7 * 24 * 60 * 60;
const max_age = "Max-Age=";

pub fn under_base(
    request: *Request,
    response: *Response,
    ctx: *Context,
    next: http.Router.Next,
) anyerror!void {
    std.debug.assert(ctx.user_data != null);

    // The first thing a request meets: the definitions it reads are kept for it alone.
    const definitions = Project.of(ctx).definitions;

    if (definitions) |cache| {
        cache.begin(ctx.arena);
    }

    defer if (definitions) |cache| cache.end();

    // And the installed plugins it reaches are each started once for it, and gone with it.
    const plugins = Project.of(ctx).sandboxed_plugins;

    if (plugins) |installed| {
        var label_buffer: [96]u8 = undefined;

        // Named before anything runs: the request's counters carry its path, not the name
        // of the first operation it calls.
        installed.request_begin();
        installed.counted(.{
            .label = std.fmt.bufPrint(&label_buffer, "{s}_{s}", .{
                @tagName(request.inner.method),
                request.inner.path[0..@min(request.inner.path.len, 80)],
            }) catch "",
        });
    }

    defer if (plugins) |installed| {
        installed.counted(.{
            .arena_bytes = http.arena_used(ctx.arena) orelse 0,
        });
        installed.request_end();
    };

    try next.run(request, response, ctx);

    const project = Project.of(ctx);
    // On the admin's own host, its own path: a shared host (Cloud's dashboard) keeps each
    // project's admin, and the cookies it sets, under that project's path.
    const base = if (project.on_admin_host(request)) project.admin_path() else project.base;

    if (base.len == 0) {
        return;
    }

    std.debug.assert(base[0] == '/');

    for (response.headers[0..response.headers_len]) |*header| {
        header.value = try value_under(ctx.arena, base, header.name, header.value);
    }
}

/// A header's value with the base in front of the address it carries, where it needs it.
fn value_under(
    arena: std.mem.Allocator,
    base: []const u8,
    name: []const u8,
    value: []const u8,
) ![]const u8 {
    std.debug.assert(base.len > 0);

    std.debug.assert(name.len > 0);

    for (address_headers) |address| {
        if (std.ascii.eqlIgnoreCase(name, address)) {
            if (!model_app.needs_base(base, value)) {
                return value;
            }

            return std.fmt.allocPrint(arena, "{s}{s}", .{ base, value });
        }
    }

    if (std.ascii.eqlIgnoreCase(name, "Set-Cookie")) {
        const kept = try cookie_under(arena, base, value);

        if (std.mem.startsWith(u8, base, branches_base)) {
            return capped(arena, kept, branch_cookie_age_max_s);
        }

        return kept;
    }

    return value;
}

/// `name=value; Path=/admin; …` kept for `<base>/admin`; a cookie without a path as it is.
fn cookie_under(arena: std.mem.Allocator, base: []const u8, cookie: []const u8) ![]const u8 {
    std.debug.assert(base.len > 0);

    std.debug.assert(cookie.len > 0);

    var attributes = std.mem.splitSequence(u8, cookie, "; ");
    var offset: u32 = 0;

    while (attributes.next()) |attribute| : (offset += @intCast(attribute.len + 2)) {
        if (!std.ascii.startsWithIgnoreCase(attribute, cookie_path)) {
            continue;
        }

        const path = attribute[cookie_path.len..];

        if (!model_app.needs_base(base, path)) {
            return cookie;
        }

        const start = offset + cookie_path.len;
        // `Path=/` is the whole base, not `<base>/`, which would leave the base itself out.
        const kept = if (std.mem.eql(u8, path, "/")) base else try std.fmt.allocPrint(
            arena,
            "{s}{s}",
            .{ base, path },
        );

        return std.fmt.allocPrint(arena, "{s}{s}{s}", .{
            cookie[0..start],
            kept,
            cookie[start + path.len ..],
        });
    }

    return cookie;
}

/// `cookie` kept no longer than `limit_s`: a longer `Max-Age` is cut to it, and a cookie with
/// none (kept until the browser closes) is left as it is.
fn capped(arena: std.mem.Allocator, cookie: []const u8, limit_s: u32) ![]const u8 {
    std.debug.assert(cookie.len > 0);
    std.debug.assert(limit_s > 0);

    var attributes = std.mem.splitSequence(u8, cookie, "; ");
    var offset: u32 = 0;

    while (attributes.next()) |attribute| : (offset += @intCast(attribute.len + 2)) {
        if (!std.ascii.startsWithIgnoreCase(attribute, max_age)) {
            continue;
        }

        const text = attribute[max_age.len..];
        const age = std.fmt.parseInt(i64, text, 10) catch return cookie;

        if (age <= limit_s) {
            return cookie;
        }

        const start = offset + max_age.len;

        return std.fmt.allocPrint(arena, "{s}{d}{s}", .{
            cookie[0..start],
            limit_s,
            cookie[start + text.len ..],
        });
    }

    return cookie;
}

test "a branch's cookies are kept under its path, for a week at most" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = "/branches/blue";

    try std.testing.expectEqualStrings(
        "v=1; Path=/branches/blue; Max-Age=604800; HttpOnly",
        try value_under(arena, base, "Set-Cookie", "v=1; Path=/; Max-Age=31536000; HttpOnly"),
    );
    try std.testing.expectEqualStrings(
        "s=1; Path=/branches/blue; Max-Age=3600",
        try value_under(arena, base, "Set-Cookie", "s=1; Path=/; Max-Age=3600"),
    );
    try std.testing.expectEqualStrings(
        "v=1; Path=/environments/dev; Max-Age=31536000",
        try value_under(arena, "/environments/dev", "Set-Cookie", "v=1; Path=/; Max-Age=31536000"),
    );
}

test "redirects and cookie paths go under the base, once" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = "/environments/dev";

    try std.testing.expectEqualStrings(
        "/environments/dev/admin",
        try value_under(arena, base, "Location", "/admin"),
    );
    try std.testing.expectEqualStrings(
        "/environments/dev/admin",
        try value_under(arena, base, "location", "/environments/dev/admin"),
    );
    try std.testing.expectEqualStrings(
        "https://example.com/",
        try value_under(arena, base, "Location", "https://example.com/"),
    );
    try std.testing.expectEqualStrings(
        "s=1; Path=/environments/dev; HttpOnly",
        try value_under(arena, base, "Set-Cookie", "s=1; Path=/; HttpOnly"),
    );
    try std.testing.expectEqualStrings(
        "a=2; Path=/environments/dev/admin",
        try value_under(arena, base, "Set-Cookie", "a=2; Path=/admin"),
    );
    try std.testing.expectEqualStrings(
        "c=3; HttpOnly",
        try value_under(arena, base, "Set-Cookie", "c=3; HttpOnly"),
    );
    try std.testing.expectEqualStrings(
        "text/html",
        try value_under(arena, base, "Content-Type", "text/html"),
    );
}
