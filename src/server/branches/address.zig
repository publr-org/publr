//! On this computer, while an agent's session runs in a branch (`address` in `aliases.zig`),
//! the site's own address and its admin show that branch: a page asked for on the live
//! server is sent on to the same page under `/branches/<name>/` (`forward.zig` passes those
//! to the branch's server), and the admin's front door (`/admin`) to the branch's admin, where
//! the slim bar says whose session it is. What changes there goes into the session.
//!
//! The live copy stays live: what visitors get, sign-in (`/auth/`), the calls devices and
//! the command make (`/api/`, `/_publr/`, MCP), media and every admin page past the front
//! door are still answered here, and a device still never writes it (`hooks.zig`). The
//! bar's way back adds `?publr_live=1`: that browser is answered with the live copy from then
//! on, until the address shows another branch. Read on every request, so a branch made,
//! merged or discarded shows at once. A site served anywhere else is never sent on.
const std = @import("std");
const http = @import("../../lib/http.zig");
const identity_module = @import("../../adapters/rest/identity.zig");
const Project = @import("../project.zig").Project;
const aliases_module = @import("aliases.zig");
const place = @import("place.zig");
const state = @import("state.zig");

const Request = http.Request;
const Response = http.Response;
const Context = http.Context;

/// The admin's front door, sent on to the branch's admin.
const front_doors = [_][]const u8{ "/admin", "/admin/" };
/// What the live copy keeps answering itself whichever branch the address shows.
const kept_prefixes = [_][]const u8{
    "/admin/",
    "/api/",
    "/auth/",
    "/media/",
    "/oauth/",
    "/mcp",
    "/branches/",
    "/environments/",
    "/_",
    "/.",
};
const location_len_max: u32 = 4096;

/// Whether a page at `path` is sent on to the branch the address shows.
pub fn sent_on(path: []const u8) bool {
    std.debug.assert(path.len > 0);

    for (front_doors) |door| {
        if (std.mem.eql(u8, path, door)) {
            return true;
        }
    }

    for (kept_prefixes) |prefix| {
        if (std.mem.startsWith(u8, path, prefix)) {
            return false;
        }
    }

    return path[0] == '/';
}

/// The router middleware, after the forwarding of `/branches/`.
pub fn showing(
    request: *Request,
    response: *Response,
    ctx: *Context,
    next: http.Router.Next,
) anyerror!void {
    std.debug.assert(ctx.user_data != null);
    std.debug.assert(request.path().len > 0);

    const shown = try shown_branch(request, ctx) orelse return next.run(request, response, ctx);
    const path = request.path();
    const query = request.query();

    try response.set_header("Cache-Control", "no-store");

    // The bar's way back: this browser gets the live copy until another branch shows.
    if (asked_past(query)) {
        const cookie = try std.fmt.allocPrint(
            ctx.arena,
            "{s}={s}; Path=/; HttpOnly; SameSite=Lax",
            .{ aliases_module.past_cookie, shown },
        );

        try response.set_header("Set-Cookie", cookie);

        return response.redirect(.see_other, path);
    }

    const passed = request.header("cookie") orelse "";
    const stepped_past = identity_module.cookie_value(passed, aliases_module.past_cookie);

    if (stepped_past != null and std.mem.eql(u8, stepped_past.?, shown)) {
        return next.run(request, response, ctx);
    }

    const separator: []const u8 = if (query.len > 0) "?" else "";

    const location = try std.fmt.allocPrint(ctx.arena, "/{s}/{s}{s}{s}{s}", .{
        place.dir_of(.branch),
        shown,
        path,
        separator,
        query,
    });

    if (location.len > location_len_max) {
        return next.run(request, response, ctx);
    }

    try response.redirect(.found, location);
}

/// The branch this request is sent on to; null where the live copy answers it.
fn shown_branch(request: *const Request, ctx: *Context) !?[]const u8 {
    std.debug.assert(ctx.user_data != null);

    const method = request.method();

    if (method != .get and method != .head) {
        return null;
    }

    if (!sent_on(request.path())) {
        return null;
    }

    // Served on this computer only, and this server is the site itself.
    if (!Project.of(ctx).test_clock()) {
        return null;
    }

    const host = state.of_context(@ptrCast(ctx)) orelse return null;

    if (!std.mem.eql(u8, host.current_name(), place.production)) {
        return null;
    }

    const aliases = try aliases_module.read(host.io, ctx.arena, host.root_dir());
    const shown = aliases.target_of(aliases_module.address) orelse return null;

    // What is live never moves on this computer; were it moved, nothing is sent on.
    if (!std.mem.eql(u8, aliases.master_target(), place.production)) {
        return null;
    }

    const found = try host.locate(ctx.arena, shown) orelse return null;

    return if (found.kind == .branch and !found.production) shown else null;
}

fn asked_past(query: []const u8) bool {
    std.debug.assert(query.len <= 1 << 16);

    const wanted = aliases_module.past_query[1..];
    var pairs = std.mem.splitScalar(u8, query, '&');

    while (pairs.next()) |pair| {
        if (std.mem.eql(u8, pair, wanted)) {
            return true;
        }
    }

    return false;
}

test "pages and the admin's front door are sent on; sign-in, calls and admin pages stay" {
    try std.testing.expect(sent_on("/"));
    try std.testing.expect(sent_on("/menu"));
    try std.testing.expect(sent_on("/admin"));
    try std.testing.expect(sent_on("/admin/"));
    try std.testing.expect(!sent_on("/admin/merge/add-menu/approve"));
    try std.testing.expect(!sent_on("/auth/branch/vouch"));
    try std.testing.expect(!sent_on("/auth/sign-on"));
    try std.testing.expect(!sent_on("/api/auth/session"));
    try std.testing.expect(!sent_on("/_publr/operator"));
    try std.testing.expect(!sent_on("/branches/add-menu/"));
    try std.testing.expect(!sent_on("/.well-known/oauth-authorization-server"));
}

test "only the bar's way back steps past" {
    try std.testing.expect(asked_past("publr_live=1"));
    try std.testing.expect(asked_past("a=b&publr_live=1"));
    try std.testing.expect(!asked_past("publr_live=0"));
    try std.testing.expect(!asked_past("xpublr_live=1"));
    try std.testing.expect(!asked_past(""));
}
