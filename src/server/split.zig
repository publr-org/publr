//! The admin on a host of its own (`serve --admin-url`): the admin never answers on the
//! site's host, and no page of the site opens as a document on the admin's, so a site's
//! scripts never share an origin with the admin's session. The admin's host keeps its
//! sandboxed frames (previews): those are not documents and pass. An administrator sent from
//! the admin to the site carries a staff pass there, which shows them the toolbar and
//! opens nothing else. The first admin page after a sign-in, and one every few hours, goes by
//! way of the site for it, so the toolbar shows however they open the site.

const std = @import("std");
const http = @import("../lib/http.zig");
const identity_module = @import("../adapters/rest/identity.zig");
const admin = @import("../adapters/admin.zig");
const registry = @import("registry.zig");
const model_app = @import("../model/app.zig");
const Project = @import("project.zig").Project;

const Request = http.Request;
const Response = http.Response;
const Context = http.Context;

/// `/_publr/staff?pass=<pass>&path=<address>` on the site's host: the pass kept, then the
/// page.
pub const staff_path = "/_publr/staff";
pub const address_len_max: u32 = 2048;
/// How long the admin goes on before it passes someone through the site again, so the pass
/// there never runs out while they use the admin.
const passed_lifetime_s: i64 = 6 * 60 * 60;

comptime {
    std.debug.assert(passed_lifetime_s * std.time.ms_per_s < identity_module.staff_lifetime_ms);
}

/// What the admin's host answers itself; everything else there is the site's.
const admin_prefixes = [_][]const u8{
    "/admin/",
    "/api/",
    "/auth/",
    "/media/",
    "/oauth/",
    "/.well-known/oauth-",
    "/mcp",
};

pub fn split(
    request: *Request,
    response: *Response,
    ctx: *Context,
    next: http.Router.Next,
) anyerror!void {
    std.debug.assert(ctx.user_data != null);
    std.debug.assert(request.path().len > 0);

    try routed(request, response, ctx, next);

    const policy = "Content-Security-Policy";

    if (never_framed(request.path()) and response.header(policy) == null) {
        try response.set_header(policy, own_frames_only);
    }

    // Reached over HTTPS (the proxy in front says so): the browser never asks this host
    // over plain HTTP again, where the session cookie would travel in the clear.
    if (identity_module.secure_suffix(request).len > 0) {
        try response.set_header("Strict-Transport-Security", https_only);
    }
}

/// A year, this host alone: a project's other hosts answer for themselves.
const https_only = "max-age=31536000";

fn routed(
    request: *Request,
    response: *Response,
    ctx: *Context,
    next: http.Router.Next,
) anyerror!void {
    std.debug.assert(ctx.user_data != null);

    const project = Project.of(ctx);
    const path = request.path();

    if (!project.split()) {
        return next.run(request, response, ctx);
    }

    std.debug.assert(project.site_origin.len > 0);

    if (project.on_admin_host(request)) {
        if (admin_side(path) or !document(request)) {
            if (unpassed(project, request)) {
                if (try pass_location(project, request, ctx.arena)) |location| {
                    try note_passed(project, request, response, ctx.arena);
                    return response.redirect(.see_other, location);
                }
            }

            return next.run(request, response, ctx);
        }

        return to_site(project, request, response, ctx.arena);
    }

    if (old_local_address(project, request)) {
        const address = try address_of(project, ctx.arena, request);

        try response.set_header("Cache-Control", "no-store");
        return response.redirect(.found, try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{
            project.site_origin,
            address,
        }));
    }

    if (std.mem.eql(u8, path, staff_path)) {
        return staff(project, request, response, ctx.arena);
    }

    const admins = std.mem.eql(u8, path, "/admin") or std.mem.startsWith(u8, path, "/admin/") or
        std.mem.eql(u8, path, "/auth/sign-on");

    if (admins) {
        return to_admin(project, request, response, ctx.arena);
    }

    return next.run(request, response, ctx);
}

/// A page of a site on this computer opened at the shared names local sites had before each
/// had its own (`localhost:<port>`, `admin.localhost:<port>`), from a bookmark say: sent to
/// the site's own address, so nothing the site sets lands on a host every site shares. Only a
/// browser's page: tools and commands that call the port at `localhost` are answered there.
fn old_local_address(project: *const Project, request: *const Request) bool {
    std.debug.assert(project.site_origin.len > 0);
    std.debug.assert(request.path().len > 0);

    const site_name = name_of(model_app.host_of(project.site_origin));

    if (!std.mem.endsWith(u8, site_name, ".localhost")) {
        return false;
    }

    const host = name_of(request.header("host") orelse return false);
    const shared = std.mem.eql(u8, host, "localhost") or std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "admin.localhost");
    const method = request.method();
    const destination = request.header("sec-fetch-dest") orelse "";

    return shared and (method == .get or method == .head) and
        std.mem.eql(u8, destination, "document") and !admin_side(request.path());
}

/// A host without its port.
fn name_of(host: []const u8) []const u8 {
    std.debug.assert(host.len <= 64 << 10);

    const colon = std.mem.lastIndexOfScalar(u8, host, ':') orelse return host;

    std.debug.assert(colon < host.len);

    return host[0..colon];
}

/// What the admin's pages and the pages that approve a tool answer with: only a page of
/// their own origin frames them, so no page of a site, on a sibling host or another port,
/// lays one under a click. A page that sets a policy of its own (a plugin's frame, a
/// preview) replaces this one.
const own_frames_only = "frame-ancestors 'self'";

fn never_framed(path: []const u8) bool {
    std.debug.assert(path.len > 0);

    return std.mem.eql(u8, path, "/admin") or std.mem.startsWith(u8, path, "/admin/") or
        std.mem.startsWith(u8, path, "/oauth/");
}

fn admin_side(path: []const u8) bool {
    std.debug.assert(path.len > 0);

    if (std.mem.eql(u8, path, "/admin")) {
        return true;
    }

    for (admin_prefixes) |prefix| {
        if (std.mem.startsWith(u8, path, prefix)) {
            return true;
        }
    }

    return false;
}

/// Opened as a page in a tab: what never runs on the admin's host. A browser that does not
/// say is taken as one.
fn document(request: *const Request) bool {
    const destination = request.header("sec-fetch-dest") orelse return true;

    std.debug.assert(destination.len <= 8 << 10);

    return std.mem.eql(u8, destination, "document");
}

/// The address asked for, the base the project is served under in front.
fn address_of(
    project: *const Project,
    arena: std.mem.Allocator,
    request: *const Request,
) ![]const u8 {
    std.debug.assert(request.path().len > 0);

    const query = request.query();
    const mark: []const u8 = if (query.len > 0) "?" else "";

    return std.fmt.allocPrint(arena, "{s}{s}{s}{s}", .{
        project.base,
        request.path(),
        mark,
        query,
    });
}

fn to_admin(
    project: *const Project,
    request: *const Request,
    response: *Response,
    arena: std.mem.Allocator,
) !void {
    std.debug.assert(project.admin_origin.len > 0);

    const address = try address_of(project, arena, request);

    try response.redirect(.see_other, try std.fmt.allocPrint(arena, "{s}{s}{s}", .{
        project.admin_origin,
        project.admin_base,
        address,
    }));
}

/// The same address on the site's host; for an administrator, through the staff pass.
fn to_site(
    project: *const Project,
    request: *const Request,
    response: *Response,
    arena: std.mem.Allocator,
) !void {
    std.debug.assert(project.site_origin.len > 0);

    if (request.method() != .get and request.method() != .head) {
        return response.text(.not_found, "Not Found");
    }

    if (try pass_location(project, request, arena)) |location| {
        try note_passed(project, request, response, arena);
        return response.redirect(.see_other, location);
    }

    try response.redirect(.see_other, try std.fmt.allocPrint(arena, "{s}{s}", .{
        project.site_origin,
        try address_of(project, arena, request),
    }));
}

/// An admin page opened in a tab by a browser the admin has not passed through the site
/// lately. Never one with a query, which may hold what the site should not be told.
fn unpassed(project: *const Project, request: *const Request) bool {
    std.debug.assert(project.split());

    const path = request.path();
    const destination = request.header("sec-fetch-dest") orelse "";
    const in_tab = std.mem.eql(u8, destination, "document");
    const page = std.mem.eql(u8, path, "/admin") or std.mem.startsWith(u8, path, "/admin/");

    if (!page or !in_tab or request.method() != .get or request.query().len > 0) {
        return false;
    }

    const cookies = request.header("cookie") orelse return false;

    return identity_module.cookie_value(cookies, project.staff_cookie) == null;
}

/// The same address on the site's host through the staff pass, for a caller who may use the
/// admin; null for anyone else.
fn pass_location(
    project: *const Project,
    request: *const Request,
    arena: std.mem.Allocator,
) !?[]const u8 {
    std.debug.assert(project.on_admin_host(request));
    std.debug.assert(project.site_origin.len > 0);

    const address = try address_of(project, arena, request);
    const identity = try identity_module.identify(request, arena, project);
    const user_id = identity.caller.user_id() orelse return null;
    var door = identity_module.context(project, arena, identity.caller);

    if (address.len > address_len_max or !registry.SDK.reaches_admin(&door)) {
        return null;
    }

    return try std.fmt.allocPrint(arena, "{s}{s}{s}?pass={s}&path={s}", .{
        project.site_origin,
        project.base,
        staff_path,
        try identity_module.staff_pass(project, arena, user_id),
        try admin.query_value(arena, address),
    });
}

/// On the admin's host the staff cookie holds no pass, only that one was just given. Where
/// both hosts are one name (two ports), the pass itself takes its place.
fn note_passed(
    project: *const Project,
    request: *const Request,
    response: *Response,
    arena: std.mem.Allocator,
) !void {
    std.debug.assert(project.on_admin_host(request));

    try response.set_header("Cache-Control", "no-store");
    try response.add_header("Set-Cookie", try std.fmt.allocPrint(
        arena,
        "{s}=1; Path=/; HttpOnly; SameSite=Lax; Max-Age={d}{s}",
        .{ project.staff_cookie, passed_lifetime_s, identity_module.secure_suffix(request) },
    ));
}

/// Where a sign-out on the admin's host goes on to `then`: by way of the site, which gives up
/// its pass, when this browser holds one; null when there is nothing to give up.
pub fn signed_out_location(
    project: *const Project,
    request: *const Request,
    response: *Response,
    arena: std.mem.Allocator,
    then: []const u8,
) !?[]const u8 {
    std.debug.assert(then.len > 0 and then[0] == '/');

    if (!project.split() or !project.on_admin_host(request)) {
        return null;
    }

    const cookies = request.header("cookie") orelse return null;

    if (identity_module.cookie_value(cookies, project.staff_cookie) == null) {
        return null;
    }

    try response.add_header("Set-Cookie", try std.fmt.allocPrint(
        arena,
        "{s}=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0{s}",
        .{ project.staff_cookie, identity_module.secure_suffix(request) },
    ));

    return try std.fmt.allocPrint(arena, "{s}{s}{s}?pass=&path={s}", .{
        project.site_origin,
        project.base,
        staff_path,
        try admin.query_value(arena, try std.fmt.allocPrint(arena, "{s}{s}", .{
            project.base,
            then,
        })),
    });
}

/// Keeps the pass on the site's host, with the readable hint the toolbar script waits for,
/// and goes on to the page. A pass that does not hold is dropped; the page opens all the same.
/// An empty one is a sign-out: the pass kept here is given up.
fn staff(
    project: *const Project,
    request: *const Request,
    response: *Response,
    arena: std.mem.Allocator,
) !void {
    std.debug.assert(project.split());

    const query = request.query();
    const pass = http.Form.query_param(arena, query, "pass") orelse "";
    const shown = http.Form.query_param(arena, query, "path") orelse "/";
    const local = shown.len > 0 and shown.len <= address_len_max and shown[0] == '/' and
        !std.mem.startsWith(u8, shown, "//") and std.mem.indexOfScalar(u8, shown, '\\') == null;
    const back = if (local) shown else "/";
    const identity = try identity_module.identify_staff(project, arena, pass);
    const cookies = request.header("cookie") orelse "";
    const held = identity_module.cookie_value(cookies, project.staff_cookie) != null;

    if (pass.len == 0 and held) {
        try response.add_header("Set-Cookie", try std.fmt.allocPrint(
            arena,
            "{s}=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0{s}",
            .{ project.staff_cookie, identity_module.secure_suffix(request) },
        ));
    } else if (identity.caller.user_id() != null) {
        const max_age_s = @divTrunc(identity_module.staff_lifetime_ms, std.time.ms_per_s);
        const secure = identity_module.secure_suffix(request);

        try response.add_header("Set-Cookie", try std.fmt.allocPrint(
            arena,
            "{s}={s}; Path=/; HttpOnly; SameSite=Lax; Max-Age={d}{s}",
            .{ project.staff_cookie, pass, max_age_s, secure },
        ));
        try response.add_header("Set-Cookie", try std.fmt.allocPrint(
            arena,
            "{s}=1; Path=/; SameSite=Lax; Max-Age={d}{s}",
            .{ project.hint_cookie, max_age_s, secure },
        ));
    }

    try response.set_header("Referrer-Policy", "no-referrer");
    try response.redirect(.see_other, back);
}

/// The toolbar's caller on the site's host: the staff pass's account.
pub fn staff_identity(
    project: *const Project,
    arena: std.mem.Allocator,
    request: *const Request,
) identity_module.IdentifyError!identity_module.Identity {
    std.debug.assert(project.split());
    std.debug.assert(!project.on_admin_host(request));

    const cookies = request.header("cookie") orelse return .{};
    const pass = identity_module.cookie_value(cookies, project.staff_cookie) orelse return .{};

    return try identity_module.identify_staff(project, arena, pass);
}

const testing_users = @import("../operations/user.zig");
const Harness = @import("../adapters/apps.zig").Harness;

const site_host = "example.test";
const admin_host = "admin.example.test";

fn split_harness(harness: *Harness) !void {
    try harness.init(.{
        .base_url = "https://" ++ site_host,
    });
    harness.flow.project.admin_origin = "https://" ++ admin_host;
    harness.flow.project.site_origin = "https://" ++ site_host;
}

/// Signs an editor in on the admin's host and answers their `Cookie` header there.
fn sign_in(harness: *Harness) ![]const u8 {
    var system = harness.inner.ctx(.system);

    _ = try registry.SDK.dispatch(&system, testing_users.Create, .{
        .email = "ed@x.test",
        .display_name = "Ed",
        .roles = &.{"editor"},
        .password = "correct horse battery",
    });

    const signed = try harness.flow.call(
        "POST /api/auth/sign-in HTTP/1.1\r\nHost: " ++ admin_host ++ "\r\n" ++
            "Origin: https://" ++ admin_host ++ "\r\nContent-Type: application/json\r\n" ++
            "Content-Length: 0\r\n\r\n",
        "{\"email\":\"ed@x.test\",\"password\":\"correct horse battery\"}",
    );
    const set_cookie = signed.header("Set-Cookie").?;

    std.debug.assert(std.mem.indexOf(u8, set_cookie, "Domain=") == null);

    return std.fmt.allocPrint(harness.arena_state.allocator(), "{s}; {s}=1", .{
        set_cookie[0..std.mem.indexOfScalar(u8, set_cookie, ';').?],
        harness.flow.project.hint_cookie,
    });
}

fn get(harness: *Harness, host: []const u8, target: []const u8, extra: []const u8) !Response {
    std.debug.assert(target.len > 0 and target[0] == '/');

    const lines = std.mem.trimEnd(u8, extra, "\r\n");
    const separator: []const u8 = if (lines.len > 0) "\r\n" else "";
    const head = try harness.flow.head("GET {s} HTTP/1.1\r\nHost: {s}{s}{s}\r\n\r\n", .{
        target,
        host,
        separator,
        lines,
    });

    return harness.flow.call(head, "");
}

fn has(text: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, text, needle) != null;
}

test "the site's host sends the admin to the admin's; the admin's sends pages to the site" {
    var harness: Harness = undefined;
    try split_harness(&harness);
    defer harness.deinit();

    const admin_page = try get(&harness, site_host, "/admin/content?type=post", "");

    try std.testing.expectEqual(http.Status.see_other, admin_page.status);
    try std.testing.expectEqualStrings(
        "https://" ++ admin_host ++ "/admin/content?type=post",
        admin_page.header("Location").?,
    );

    const sign_on = try get(&harness, site_host, "/auth/sign-on?token=abc", "");

    try std.testing.expectEqualStrings(
        "https://" ++ admin_host ++ "/auth/sign-on?token=abc",
        sign_on.header("Location").?,
    );

    const page = try get(&harness, admin_host, "/?a=1", "Sec-Fetch-Dest: document\r\n");

    try std.testing.expectEqual(http.Status.see_other, page.status);
    const site_page = "https://" ++ site_host ++ "/?a=1";

    try std.testing.expectEqualStrings(site_page, page.header("Location").?);

    // The admin's own pages stay; so does the site's page as a frame's (the preview).
    const login = try get(&harness, admin_host, "/admin/login", "Sec-Fetch-Dest: document\r\n");

    try std.testing.expectEqual(http.Status.ok, login.status);
    try std.testing.expectEqualStrings(own_frames_only, login.header("Content-Security-Policy").?);
    try std.testing.expect(login.header("Strict-Transport-Security") == null);

    // Behind a proxy that took the request over HTTPS, the host is HTTPS only from then on.
    const secure_lines = "Sec-Fetch-Dest: document\r\nX-Forwarded-Proto: https\r\n";
    const secure = try get(&harness, admin_host, "/admin/login", secure_lines);

    try std.testing.expectEqualStrings(https_only, secure.header("Strict-Transport-Security").?);
}

test "an administrator reaches the site with a pass that shows the toolbar and nothing else" {
    var harness: Harness = undefined;
    try split_harness(&harness);
    defer harness.deinit();

    const arena = harness.arena_state.allocator();
    const cookie = try sign_in(&harness);
    const cookie_line = try std.fmt.allocPrint(arena, "Cookie: {s}\r\n", .{cookie});
    const framed = try get(&harness, admin_host, "/", try std.mem.concat(
        arena,
        u8,
        &.{ "Sec-Fetch-Dest: iframe\r\n", cookie_line },
    ));

    // In a frame on the admin's host, the page is sandboxed as ever.
    try std.testing.expect(framed.header("Content-Security-Policy") != null);

    const sent = try get(&harness, admin_host, "/", try std.mem.concat(
        arena,
        u8,
        &.{ "Sec-Fetch-Dest: document\r\n", cookie_line },
    ));
    const location = sent.header("Location").?;

    try std.testing.expect(std.mem.startsWith(u8, location, "https://" ++ site_host ++
        staff_path ++ "?pass="));

    const kept = try get(&harness, site_host, location["https://".len + site_host.len ..], "");

    try std.testing.expectEqualStrings("/", kept.header("Location").?);

    var staff_cookie: []const u8 = "";

    for (kept.headers[0..kept.headers_len]) |header| {
        if (std.mem.startsWith(u8, header.value, harness.flow.project.staff_cookie)) {
            staff_cookie = header.value[0..std.mem.indexOfScalar(u8, header.value, ';').?];
        }
    }

    try std.testing.expect(staff_cookie.len > 0);

    const with_pass = try std.fmt.allocPrint(arena, "Cookie: {s}\r\n", .{staff_cookie});
    const bar = try get(&harness, site_host, "/_publr/toolbar?path=/", with_pass);

    try std.testing.expect(has(bar.body, "\"signed_in\":true"));
    try std.testing.expect(has(bar.body, "\"admin\":\"https://" ++ admin_host ++ "/admin\""));

    // The pass is no session: the site's host answers it as nobody.
    const session = try get(&harness, site_host, "/api/auth/session", with_pass);

    try std.testing.expect(!has(session.body, "ed@x.test"));

    // The admin's session, reaching the site's host (two ports on one name), opens no shell.
    const page = try get(&harness, site_host, "/", try std.mem.concat(
        arena,
        u8,
        &.{ "Sec-Fetch-Dest: document\r\n", cookie_line },
    ));

    try std.testing.expect(!has(page.body, "data-publr-shell"));
    try std.testing.expect(page.header("Content-Security-Policy") == null);

    // Nor core's API: on the site's host the admin's session is nobody's, on its own it is
    // the administrator's.
    const on_site = try get(&harness, site_host, "/api/auth/session", cookie_line);
    const on_admin = try get(&harness, admin_host, "/api/auth/session", cookie_line);

    try std.testing.expect(has(on_site.body, "\"authenticated\":false"));
    try std.testing.expect(has(on_admin.body, "\"authenticated\":true"));
}

test "a visitor signed in on the site's host is signed in, offered no admin" {
    var harness: Harness = undefined;
    try split_harness(&harness);
    defer harness.deinit();

    var system = harness.inner.ctx(.system);

    _ = try registry.SDK.dispatch(&system, @import("../operations/role.zig").Create, .{
        .name = "shopper",
        .label = "Shopper",
    });
    _ = try registry.SDK.dispatch(&system, testing_users.Create, .{
        .email = "ada@x.test",
        .display_name = "Ada",
        .roles = &.{"shopper"},
        .password = "correct horse battery",
    });

    const signed = try harness.flow.call(
        "POST /api/auth/sign-in HTTP/1.1\r\nHost: " ++ site_host ++ "\r\n" ++
            "Origin: https://" ++ site_host ++ "\r\nContent-Type: application/json\r\n" ++
            "Content-Length: 0\r\n\r\n",
        "{\"email\":\"ada@x.test\",\"password\":\"correct horse battery\"}",
    );
    const set_cookie = signed.header("Set-Cookie").?;
    const arena = harness.arena_state.allocator();
    const cookie_line = try std.fmt.allocPrint(arena, "Cookie: {s}\r\n", .{
        set_cookie[0..std.mem.indexOfScalar(u8, set_cookie, ';').?],
    });
    const bar = try get(&harness, site_host, "/_publr/toolbar?path=/", cookie_line);

    try std.testing.expect(has(bar.body, "\"signed_in\":true"));
    try std.testing.expect(has(bar.body, "\"admin\":\"\""));

    const nobody = try get(&harness, site_host, "/_publr/toolbar?path=/", "");

    try std.testing.expect(has(nobody.body, "\"signed_in\":false"));
}

test "an admin page goes by way of the site once, for its pass; a sign-out gives it up" {
    var harness: Harness = undefined;
    try split_harness(&harness);
    defer harness.deinit();

    const arena = harness.arena_state.allocator();
    const cookie = try sign_in(&harness);
    const staff_cookie = harness.flow.project.staff_cookie;
    const opened = "Sec-Fetch-Dest: document\r\nCookie: ";
    const lines = try std.fmt.allocPrint(arena, "{s}{s}\r\n", .{ opened, cookie });
    const sent = try get(&harness, admin_host, "/admin/content", lines);
    const location = sent.header("Location").?;

    try std.testing.expect(std.mem.startsWith(u8, location, "https://" ++ site_host ++
        staff_path ++ "?pass=toolbar."));

    var noted = false;

    for (sent.headers[0..sent.headers_len]) |header| {
        noted = noted or (std.ascii.eqlIgnoreCase(header.name, "Set-Cookie") and
            std.mem.startsWith(u8, header.value, staff_cookie));
    }

    try std.testing.expect(noted);

    // The site keeps the pass and goes back to the page, which then opens.
    const kept = try get(&harness, site_host, location["https://".len + site_host.len ..], "");

    try std.testing.expectEqualStrings("/admin/content", kept.header("Location").?);
    try std.testing.expect(std.mem.startsWith(u8, kept.header("Set-Cookie").?, staff_cookie));

    const again = try get(&harness, admin_host, "/admin/content", try std.fmt.allocPrint(
        arena,
        "{s}{s}; {s}=1\r\n",
        .{ opened, cookie, staff_cookie },
    ));

    try std.testing.expectEqual(http.Status.ok, again.status);

    // Nothing but a page opened in a tab goes: not a frame's, a script's, one with a query,
    // or one nobody is signed in to.
    const framed = try std.fmt.allocPrint(arena, "Sec-Fetch-Dest: iframe\r\nCookie: {s}\r\n", .{
        cookie,
    });
    const asked = try get(&harness, admin_host, "/admin/content?type=post", lines);
    const nobody = try get(&harness, admin_host, "/admin/login", "Sec-Fetch-Dest: document\r\n");

    for ([_]Response{
        try get(&harness, admin_host, "/admin/content", framed),
        try get(&harness, admin_host, "/api/auth/session", lines),
        asked,
        nobody,
    }) |answer| {
        try std.testing.expectEqual(http.Status.ok, answer.status);
    }

    const held = try std.fmt.allocPrint(arena, "Cookie: {s}=toolbar.u1.1.00\r\n", .{staff_cookie});
    const sign_out = staff_path ++ "?pass=&path=/admin/login";
    const given_up = try get(&harness, site_host, sign_out, held);

    try std.testing.expectEqualStrings("/admin/login", given_up.header("Location").?);
    try std.testing.expect(has(given_up.header("Set-Cookie").?, "Max-Age=0"));
}

test "a forged pass keeps nothing" {
    var harness: Harness = undefined;
    try split_harness(&harness);
    defer harness.deinit();

    const kept = try get(&harness, site_host, staff_path ++ "?pass=toolbar.u1.9999999999999.00" ++
        "&path=//evil.test", "");

    try std.testing.expectEqualStrings("/", kept.header("Location").?);
    try std.testing.expect(kept.header("Set-Cookie") == null);
}

test "a file uploaded on the admin's host is added for the person signed in there" {
    var harness: Harness = undefined;
    try split_harness(&harness);
    defer harness.deinit();

    const root = try harness.scratch.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        harness.arena_state.allocator(),
    );
    var disk = try @import("../lib/files.zig").Disk.open(std.testing.io, root);
    defer disk.close();

    harness.flow.project.files = .{
        .disk = &disk,
    };

    const arena = harness.arena_state.allocator();
    const cookie = try sign_in(&harness);
    const library = try get(&harness, admin_host, "/admin/media", try std.fmt.allocPrint(
        arena,
        "Cookie: {s}\r\n",
        .{cookie},
    ));
    const marker = "name=\"publr-csrf\" content=\"";
    const start = (std.mem.indexOf(u8, library.body, marker) orelse return error.NoCsrf) +
        marker.len;
    const csrf = library.body[start..][0..std.mem.indexOfScalar(u8, library.body[start..], '"').?];

    try std.testing.expect(csrf.len > 0);

    const head = try harness.flow.head(
        "POST /media/upload?filename=notes.txt HTTP/1.1\r\nHost: {s}\r\n" ++
            "Origin: https://{s}\r\nCookie: {s}\r\nX-Csrf-Token: {s}\r\n" ++
            "Content-Length: 5\r\n\r\n",
        .{ admin_host, admin_host, cookie, csrf },
    );
    const uploaded = try harness.flow.call(head, "notes");

    try std.testing.expectEqual(.created, uploaded.status);
}

test "an admin on a shared host answers under its own path, its cookies kept there" {
    var harness: Harness = undefined;
    try split_harness(&harness);
    defer harness.deinit();

    // Publr Cloud: every project's admin on the dashboard's host, each under its own path.
    harness.flow.project.admin_base = "/spaces/ada/shop";

    const admin_page = try get(&harness, site_host, "/admin/content", "");

    try std.testing.expectEqualStrings(
        "https://" ++ admin_host ++ "/spaces/ada/shop/admin/content",
        admin_page.header("Location").?,
    );

    // The proxy in front takes the path off; what the admin sends back carries it again.
    var system = harness.inner.ctx(.system);

    _ = try registry.SDK.dispatch(&system, testing_users.Create, .{
        .email = "ed@x.test",
        .display_name = "Ed",
        .roles = &.{"editor"},
        .password = "correct horse battery",
    });

    const signed = try harness.flow.call(
        "POST /api/auth/sign-in HTTP/1.1\r\nHost: " ++ admin_host ++ "\r\n" ++
            "Origin: https://" ++ admin_host ++ "\r\nContent-Type: application/json\r\n" ++
            "Content-Length: 0\r\n\r\n",
        "{\"email\":\"ed@x.test\",\"password\":\"correct horse battery\"}",
    );

    for (signed.headers[0..signed.headers_len]) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "Set-Cookie")) {
            try std.testing.expect(has(header.value, "Path=/spaces/ada/shop;"));
        }
    }

    const login = try get(&harness, admin_host, "/admin", "Sec-Fetch-Dest: document\r\n");
    const location = login.header("Location") orelse "";

    try std.testing.expect(std.mem.startsWith(u8, location, "/spaces/ada/shop/admin"));
}
