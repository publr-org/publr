//! `/auth/<provider>` and `/auth/<provider>/callback`: the core's side of signing in with a
//! provider, built-in or installed. The start sends the browser to the provider (a state and
//! a PKCE pair kept in a short cookie), asks for an email or a number, or shows a passkey
//! prompt (`sign_in_pages.zig`); the callback checks what came back, runs the provider's
//! `exchange` (who it stands for, within a short time), and turns that into a session (or a
//! link, for someone signed in).

const std = @import("std");
const sdk = @import("../../sdk.zig");
const registry = @import("../../server/registry.zig");
const identity_operations = @import("../../operations/identity.zig");
const providers = @import("../../operations/identity/providers.zig");
const steps = @import("../../operations/identity/sign_in_steps.zig");
const sign_in = @import("../../model/sign_in.zig");
const identity_module = @import("identity.zig");
const rest_auth = @import("auth.zig");
const http = @import("../../lib/http.zig");
const pages = @import("sign_in_pages.zig");
const Project = @import("../../server/project.zig").Project;

const Error = http.Error;
const Request = http.Request;
const Response = http.Response;
const Context = http.Context;
const Declared = sign_in.Declared;

pub const cookie_name = "publr_auth";
pub const cookie_lifetime_s = round_trip.cookie_lifetime_s;
pub const refused_path = "/admin/login?identity=refused";
/// The provider gave no answer in time, or an error: "Try again".
pub const failed_path = "/admin/login?identity=failed";
pub const verifier_len = round_trip.verifier_len;
pub const next_len_max = round_trip.next_len_max;
pub const callback_origin_variable = round_trip.callback_origin_variable;
pub const round_trip = @import("round_trip.zig");

pub const routes_count: u32 = 4;

pub fn register(router: *http.Router) void {
    std.debug.assert(router.routes_len < router.routes.len - routes_count);
    const before = router.routes_len;

    router.get("/auth/:provider", &start);
    router.post("/auth/:provider", &pages.ask);
    router.get("/auth/:provider/callback", &callback);
    router.post("/auth/:provider/callback", &posted);

    std.debug.assert(router.routes_len == before + routes_count);
}

fn start(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    const arena = ctx.arena;
    const provider = try offered(request, ctx) orelse return unknown(response);
    const next = next_of(arena, request.query());

    switch (sign_in.way_of(provider)) {
        .proxy => return from_request(request, response, ctx, provider, next),
        .redirect => return redirect(request, response, ctx, provider, next),
        .ask => return pages.ask_page(request, response, ctx, provider, next),
        .browser => return pages.prompt_page(request, response, ctx, provider, next),
        .link => return unknown(response),
    }
}

/// `next` from a query or a form: a path on this site, else `/`.
pub fn next_of(arena: std.mem.Allocator, source: []const u8) []const u8 {
    std.debug.assert(next_len_max > 0);

    const wanted = http.Form.query_param(arena, source, "next") orelse "/";
    const local = rest_auth.local_path(wanted) and wanted.len <= next_len_max;

    return if (local) wanted else "/";
}

fn redirect(
    request: *Request,
    response: *Response,
    ctx: *Context,
    provider: Declared,
    next: []const u8,
) Error!void {
    std.debug.assert(provider.authorize.len > 0);
    std.debug.assert(next.len > 0 and next[0] == '/');

    const arena = ctx.arena;
    const project = Project.of(ctx);
    const begun = try round_trip.begin(arena, project.io, request, cookie_name, next);
    var system = identity_module.context(project, arena, .system);
    const location = steps.call(&system, provider, provider.authorize, steps.public.Authorize, .{
        .callback_url = try callback_url(arena, request, sign_in.path_of(provider)),
        .state = begun.state,
        .code_challenge = begun.challenge,
    }, steps.public.Location) catch return response.redirect(.see_other, refused_path);

    try response.set_header("Set-Cookie", begun.cookie);
    try response.set_header("Cache-Control", "no-store");
    try response.redirect(.see_other, location.url);
}

fn callback(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    const arena = ctx.arena;
    const provider = try offered(request, ctx) orelse return unknown(response);
    const query = request.query();

    try response.set_header("Cache-Control", "no-store");

    switch (sign_in.way_of(provider)) {
        .redirect => {},
        // A link someone asked for: a page first, so a mail scanner opening it uses nothing.
        .ask => return pages.confirm_page(request, response, ctx, provider, query),
        .link => {
            const code = http.Form.query_param(arena, query, "code") orelse "";

            return use_link(request, response, ctx, provider, code, next_of(arena, query));
        },
        .proxy, .browser => return unknown(response),
    }

    const cleared = try round_trip.cleared(arena, request, cookie_name);
    const kept = round_trip.pending(request, arena, cookie_name) orelse {
        return refuse(response, cleared, "no sign-in cookie came back", null);
    };
    const state = http.Form.query_param(arena, query, "state") orelse "";
    const code = http.Form.query_param(arena, query, "code") orelse "";
    const same_state = std.mem.eql(u8, state, kept.state);
    const failed = http.Form.query_param(arena, query, "error") != null;

    if (!same_state or code.len == 0 or failed) {
        const why = if (failed)
            "the provider answered with an error"
        else if (!same_state) "the state did not match" else "no code came back";

        return refuse(response, cleared, why, null);
    }

    const claims = try exchanged(request, response, ctx, provider, cleared, .{
        .callback_url = try callback_url(arena, request, sign_in.path_of(provider)),
        .code = code,
        .code_verifier = kept.verifier,
    }) orelse return;

    try settle(request, response, Project.of(ctx), input_of(provider, claims), kept.next, cleared);
}

/// A form posted back: a link someone asked for, confirmed with a click, or a passkey
/// prompt's answer.
fn posted(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    const arena = ctx.arena;
    const provider = try offered(request, ctx) orelse return unknown(response);
    const body = request.body;
    const code = http.Form.query_param(arena, body, "code") orelse "";
    const next = next_of(arena, body);

    try response.set_header("Cache-Control", "no-store");

    if (identity_module.origin_of(request) == .foreign) {
        return response.text(.forbidden, "cross-origin request refused");
    }

    switch (sign_in.way_of(provider)) {
        .ask => return use_link(request, response, ctx, provider, code, next),
        .browser => return pages.prompted(request, response, ctx, provider, code),
        .redirect, .proxy, .link => return unknown(response),
    }
}

/// A one-time link came back: used up, then the provider says who it was made for.
fn use_link(
    request: *Request,
    response: *Response,
    ctx: *Context,
    provider: Declared,
    code: []const u8,
    next: []const u8,
) Error!void {
    std.debug.assert(next.len > 0 and next[0] == '/');
    std.debug.assert(provider.exchange.len > 0);

    const arena = ctx.arena;
    const project = Project.of(ctx);
    const cleared = try round_trip.cleared(arena, request, cookie_name);
    var system = identity_module.context(project, arena, .system);
    const used = registry.SDK.dispatch(&system, identity_operations.links.UseLink, .{
        .provider = provider.name,
        .code = code,
    }) catch |err| return refuse(response, cleared, "the link was used, expired or wrong", err);
    const claims = try exchanged(request, response, ctx, provider, cleared, .{
        .callback_url = try callback_url(arena, request, sign_in.path_of(provider)),
        .code = code,
        .value = used.value,
    }) orelse return;

    try settle(request, response, project, input_of(provider, claims), next, cleared);
}

/// The provider's claims for `asked`, or null once the browser was sent back with "Try
/// again".
pub fn exchanged(
    request: *const Request,
    response: *Response,
    ctx: *Context,
    provider: Declared,
    cleared: []const u8,
    asked: steps.public.Callback,
) Error!?steps.public.Claims {
    std.debug.assert(provider.exchange.len > 0);
    std.debug.assert(request.path().len > 0);

    var system = identity_module.context(Project.of(ctx), ctx.arena, .system);
    const limit_ms = sign_in.exchange_ms_max;
    const claims = steps.exchange(&system, provider, asked, limit_ms) catch {
        try exchange_failed(response, cleared);

        return null;
    };

    return claims;
}

pub fn input_of(provider: Declared, claims: steps.public.Claims) identity_operations.Input {
    std.debug.assert(std.mem.eql(u8, claims.provider, provider.name));
    std.debug.assert(claims.subject.len > 0);

    return .{
        .provider = provider.name,
        .id = claims.subject,
        .email = claims.email,
        .verified = claims.verified,
        .name = claims.name,
        .avatar = claims.avatar,
    };
}

/// The route's provider, when it is declared and offered.
pub fn offered(request: *const Request, ctx: *Context) Error!?Declared {
    std.debug.assert(ctx.user_data != null);

    const path = request.params.get("provider") orelse return null;

    std.debug.assert(path.len > 0);

    var reading = identity_module.context(Project.of(ctx), ctx.arena, .system);
    const provider = providers.find_path(&reading, path) catch return null;
    const found = provider orelse return null;
    const offering = providers.available(&reading, found) catch return null;

    return if (offering) found else null;
}

/// A provider read from the request: the header the proxy in front set names the person,
/// and they are signed in at once, with no redirect and no exchange.
fn from_request(
    request: *Request,
    response: *Response,
    ctx: *Context,
    provider: Declared,
    next: []const u8,
) Error!void {
    std.debug.assert(next.len > 0 and next[0] == '/');
    std.debug.assert(provider.from_request != null);

    const arena = ctx.arena;
    const project = Project.of(ctx);
    const reading = provider.from_request.?;
    // Signing in through the proxy ends a sign-out (`signed_out_cookie_name`), whatever the
    // outcome: a refusal says so instead.
    const cleared = try identity_module.signed_out_cookie(request, arena, false);

    try response.set_header("Cache-Control", "no-store");

    var system = identity_module.context(project, arena, .system);
    const claims = identity_module.proxy_claims(&system, provider, request) orelse {
        return refuse(response, cleared, "the proxy's header does not check out", null);
    };
    var new_account_roles: ?[]const []const u8 = null;

    if (reading.organization_member.len > 0) {
        const member = steps.call(
            &system,
            provider,
            reading.organization_member,
            steps.public.Claims,
            claims,
            steps.public.Member,
        ) catch |err| {
            return refuse(response, cleared, "deciding what a new organization member gets", err);
        };

        new_account_roles = member.roles;
    }

    var in = input_of(provider, claims);

    in.new_account_roles = new_account_roles;

    try settle(request, response, project, in, next, cleared);
}

/// Someone signed in gains the identity; anyone else becomes the account it belongs to.
pub fn settle(
    request: *Request,
    response: *Response,
    project: *Project,
    in: identity_operations.Input,
    next: []const u8,
    cleared: []const u8,
) Error!void {
    std.debug.assert(next.len > 0 and next[0] == '/');
    std.debug.assert(in.provider.len > 0);

    const arena = response.arena;
    const visitor = try identity_module.identify_or_answer(
        request,
        response,
        arena,
        project,
    ) orelse return;
    var system = identity_module.context(project, arena, .system);

    system.visitor = @import("../apps/visitor.zig").of(project, request) orelse "";

    if (visitor.caller.user_id()) |user_id| {
        // Signed in already as the account this identity is (a copy handing its person on
        // to a page again): nothing to link, on to the page.
        if (try linked_to(&system, in, user_id)) {
            try response.set_header("Set-Cookie", cleared);

            return response.redirect(.see_other, next);
        }

        _ = registry.SDK.dispatch(&system, identity_operations.Link, .{
            .user = user_id,
            .provider = in.provider,
            .id = in.id,
            .email = in.email,
            .verified = in.verified,
            .name = in.name,
            .avatar = in.avatar,
        }) catch |err| return refuse(response, cleared, "linking the identity", err);

        try response.set_header("Set-Cookie", cleared);

        return response.redirect(.see_other, next);
    }

    const out = registry.SDK.dispatch(&system, identity_operations.SignIn, in) catch |err| {
        return refuse(response, cleared, "signing the identity in", err);
    };

    try identity_module.set_session_cookie(
        project,
        request,
        response,
        arena,
        out.token,
        out.expires_at,
        system.now_ms,
    );
    try response.add_header("Set-Cookie", cleared);
    // Signed in again by choice: the mark a sign-out left goes.
    try response.add_header("Set-Cookie", try identity_module.signed_out_cookie(
        request,
        arena,
        false,
    ));
    try response.redirect(.see_other, next);
}

/// Whether the account `user_id` holds the identity `in` already.
fn linked_to(system: *sdk.Ctx, in: identity_operations.Input, user_id: []const u8) Error!bool {
    std.debug.assert(user_id.len > 0);
    std.debug.assert(in.provider.len > 0);

    const held = registry.SDK.dispatch(system, identity_operations.List, .{
        .user = user_id,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };

    for (held.identities) |one| {
        if (std.mem.eql(u8, one.provider, in.provider) and std.mem.eql(u8, one.id, in.id)) {
            return true;
        }
    }

    return false;
}

pub fn unknown(response: *Response) Error!void {
    std.debug.assert(response.body.len == 0);
    std.debug.assert(refused_path.len > 0);

    try response.text(.not_found, "no such provider");
}

/// Back to the login form; the server's log says why, as the browser is never told.
pub fn refuse(
    response: *Response,
    cleared: []const u8,
    why: []const u8,
    err: ?anyerror,
) Error!void {
    std.debug.assert(cleared.len > cookie_name.len);
    std.debug.assert(refused_path[0] == '/');

    if (err) |failure| {
        std.log.warn("sign-in with a provider refused: {s}: {t}", .{ why, failure });
    } else {
        std.log.warn("sign-in with a provider refused: {s}", .{why});
    }

    try response.set_header("Set-Cookie", cleared);
    try response.redirect(.see_other, refused_path);
}

/// Back to the login form with "Try again": the exchange logged why, under the provider.
fn exchange_failed(response: *Response, cleared: []const u8) Error!void {
    std.debug.assert(cleared.len > cookie_name.len);
    std.debug.assert(failed_path[0] == '/');

    try response.set_header("Set-Cookie", cleared);
    try response.redirect(.see_other, failed_path);
}

/// `<scheme>://<host>/auth/<provider>/callback`, as the provider must send the browser back:
/// the request's own origin, unless `PUBLR_AUTH_CALLBACK_ORIGIN` names another.
pub fn callback_url(
    arena: std.mem.Allocator,
    request: *const Request,
    name: []const u8,
) Error![]const u8 {
    std.debug.assert(name.len > 0);

    const advertised = environment.get(callback_origin_variable);

    return callback_url_at(arena, advertised, request, name);
}

fn callback_url_at(
    arena: std.mem.Allocator,
    advertised: ?[]const u8,
    request: *const Request,
    name: []const u8,
) Error![]const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(advertised == null or advertised.?.len > 0);

    const path = try std.fmt.allocPrint(arena, "/auth/{s}/callback", .{name});

    return round_trip.return_url_at(arena, advertised, request, path);
}

const user_operations = @import("../../operations/user.zig");
const environment = @import("../../lib/environment.zig");
const ids = @import("../../lib/id.zig");

const Flow = struct {
    app: http.App,
    project: Project,
    arena: std.mem.Allocator,
    seen: sdk.provider.testing.Seen = .{},
    stand_in: sdk.context.SignInStandIn = undefined,

    fn init(flow: *Flow, harness: *sdk.testing.Harness, arena: std.mem.Allocator) void {
        std.debug.assert(harness.fixture.connection.transaction_depth == 0);

        flow.* = .{
            .app = http.App.offline(.{}),
            .project = .{
                .connection = &harness.fixture.connection,
                .auth = &harness.auth,
                .io = std.testing.io,
            },
            .arena = arena,
        };
        flow.stand_in = .{
            .providers = &sdk.provider.testing.without_proxy,
            .context = &flow.seen,
            .answer = &sdk.provider.testing.answer,
        };
        flow.project.sign_in_stand_in = &flow.stand_in;
        flow.app.user_data = &flow.project;
        register(flow.app.router());

        std.debug.assert(flow.app.routes.routes_len == routes_count);
    }

    fn get(flow: *Flow, path: []const u8, cookie: []const u8) !http.Response {
        std.debug.assert(path[0] == '/');

        return flow.get_with(path, cookie, "");
    }

    /// A GET carrying `lines` too: whole header lines, each ending in CRLF.
    fn get_with(
        flow: *Flow,
        path: []const u8,
        cookie: []const u8,
        lines: []const u8,
    ) !http.Response {
        std.debug.assert(path[0] == '/');
        std.debug.assert(lines.len == 0 or std.mem.endsWith(u8, lines, "\r\n"));

        const head = try std.fmt.allocPrint(
            flow.arena,
            "GET {s} HTTP/1.1\r\nHost: h\r\nCookie: {s}\r\n{s}\r\n",
            .{ path, cookie, lines },
        );
        const parsed = try http.parse(head);
        const wire = parsed.complete;
        var request: http.Request = .{
            .inner = &wire,
            .body = "",
        };

        return flow.app.handle(flow.arena, &request);
    }

    /// A same-origin form POST.
    fn post(flow: *Flow, path: []const u8, cookie: []const u8, body: []const u8) !http.Response {
        std.debug.assert(path[0] == '/');
        std.debug.assert(body.len < 8 << 10);

        const head = try std.fmt.allocPrint(
            flow.arena,
            "POST {s} HTTP/1.1\r\nHost: h\r\nOrigin: http://h\r\nCookie: {s}\r\n" ++
                "Content-Type: application/x-www-form-urlencoded\r\n" ++
                "Content-Length: {d}\r\n\r\n",
            .{ path, cookie, body.len },
        );
        const parsed = try http.parse(head);
        const wire = parsed.complete;
        var request: http.Request = .{
            .inner = &wire,
            .body = body,
        };

        return flow.app.handle(flow.arena, &request);
    }

    fn callback(flow: *Flow, state: []const u8, code: []const u8) ![]const u8 {
        std.debug.assert(state.len > 0);
        std.debug.assert(code.len > 0);

        return std.fmt.allocPrint(
            flow.arena,
            "/auth/trusting/callback?state={s}&code={s}",
            .{ state, code },
        );
    }

    /// The start route's cookie pair and its state.
    fn begin(flow: *Flow, path: []const u8) !struct {
        cookie: []const u8,
        state: []const u8,
    } {
        std.debug.assert(std.mem.startsWith(u8, path, "/auth/"));

        const started = try flow.get(path, "");
        try std.testing.expectEqual(@as(u16, 303), started.status.code());

        const set = started.header("Set-Cookie").?;
        const pair = set[0..std.mem.indexOfScalar(u8, set, ';').?];
        const state = pair[cookie_name.len + 1 ..][0..ids.len];

        return .{
            .cookie = pair,
            .state = state,
        };
    }
};

test "start keeps state and PKCE in a cookie and sends the browser to the provider" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var flow: Flow = undefined;
    flow.init(&harness, arena_state.allocator());

    const started = try flow.get("/auth/trusting?next=/admin", "");
    const location = started.header("Location").?;
    const cookie = started.header("Set-Cookie").?;
    const state = cookie[cookie_name.len + 1 ..][0..ids.len];
    const verifier = cookie[cookie_name.len + 1 + ids.len + 1 ..][0..verifier_len];
    var challenge_buffer: [43]u8 = undefined;
    const challenge = round_trip.challenge_of(verifier, &challenge_buffer);
    const expected = try std.fmt.allocPrint(flow.arena, "https://provider.test/authorize?" ++
        "redirect_uri=http://h/auth/trusting/callback&state={s}&code_challenge={s}", .{
        state,
        challenge,
    });

    try std.testing.expectEqualStrings(expected, location);
    const attributes = "; Path=/auth; HttpOnly; SameSite=Lax; Max-Age=600";
    try std.testing.expect(std.mem.indexOf(u8, cookie, attributes) != null);
    try std.testing.expectEqualStrings("no-store", started.header("Cache-Control").?);

    try std.testing.expectEqual(@as(u16, 404), (try flow.get("/auth/missing", "")).status.code());
    try std.testing.expectEqual(@as(u16, 404), (try flow.get("/auth/github", "")).status.code());
}

test "callback signs in with the right state, refuses everything else, and links when signed in" {
    // Refusals are what this checks: their warnings are expected.
    std.testing.log_level = .err;

    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var flow: Flow = undefined;
    flow.init(&harness, arena_state.allocator());

    var system = harness.ctx(.system);
    try user_operations.seed_admin(&system);

    const begun = try flow.begin("/auth/trusting?next=/admin/content");
    const good = try flow.callback(begun.state, "7:admin@example.com");

    const bare = try flow.get(good, "");
    try std.testing.expectEqualStrings(refused_path, bare.header("Location").?);

    const refused = [_][]const u8{
        try flow.callback("nope", "7:admin@example.com"),
        try flow.callback(begun.state, "9:eve@example.com"),
        try flow.callback(begun.state, "7:admin@example.com:unverified"),
    };

    for (refused) |path| {
        const answer = try flow.get(path, begun.cookie);
        try std.testing.expectEqualStrings(refused_path, answer.header("Location").?);
        const set = answer.header("Set-Cookie").?;
        try std.testing.expect(std.mem.indexOf(u8, set, "Max-Age=0") != null);
    }

    // The exchange failed (refused code, provider down): "Try again".
    for ([_][]const u8{ "refuse", "down" }) |code| {
        const answer = try flow.get(try flow.callback(begun.state, code), begun.cookie);
        try std.testing.expectEqualStrings(failed_path, answer.header("Location").?);
    }

    const signed = try flow.get(good, begun.cookie);
    try std.testing.expectEqual(@as(u16, 303), signed.status.code());
    try std.testing.expectEqualStrings("/admin/content", signed.header("Location").?);
    const session_cookie = signed.header("Set-Cookie").?;
    const session_prefix = identity_module.cookie_name ++ "=";
    try std.testing.expect(std.mem.startsWith(u8, session_cookie, session_prefix));
    const session_pair = session_cookie[0..std.mem.indexOfScalar(u8, session_cookie, ';').?];

    // Signed in already: a second provider is linked, no new session.
    const again = try flow.begin("/auth/trusting");
    const link_path = try flow.callback(again.state, "8:other@example.com");
    const both = try std.fmt.allocPrint(flow.arena, "{s}; {s}", .{ session_pair, again.cookie });
    const linked = try flow.get(link_path, both);
    try std.testing.expectEqualStrings("/", linked.header("Location").?);
    try std.testing.expect(std.mem.indexOf(u8, linked.header("Set-Cookie").?, "Max-Age=0") != null);

    const admin = (try registry.SDK.dispatch(&system, user_operations.List, .{})).users[0];
    const list = identity_operations.List;
    const mine = try registry.SDK.dispatch(&system, list, .{
        .user = admin.id,
    });
    try std.testing.expectEqual(@as(usize, 2), mine.identities.len);
    try std.testing.expectEqualStrings("8", mine.identities[1].id);

    // The same identity again, signed in as its account: on to the page, nothing linked.
    const third = try flow.begin("/auth/trusting");
    const same_path = try flow.callback(third.state, "8:other@example.com");
    const same_cookies = try std.fmt.allocPrint(flow.arena, "{s}; {s}", .{
        session_pair,
        third.cookie,
    });
    const same = try flow.get(same_path, same_cookies);
    try std.testing.expectEqualStrings("/", same.header("Location").?);

    const still = try registry.SDK.dispatch(&system, list, .{
        .user = admin.id,
    });
    try std.testing.expectEqual(@as(usize, 2), still.identities.len);
}

test "an advertised origin replaces the request's own in the callback" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const head = "GET /auth/github HTTP/1.1\r\nHost: publr.localhost:8085\r\n\r\n";
    const parsed = try http.parse(head);
    const wire = parsed.complete;
    const request: http.Request = .{
        .inner = &wire,
        .body = "",
    };

    const own = try callback_url_at(arena, null, &request, "github");
    try std.testing.expectEqualStrings("http://publr.localhost:8085/auth/github/callback", own);

    const elsewhere = try callback_url_at(arena, "https://dev.publr.app", &request, "github");
    try std.testing.expectEqualStrings("https://dev.publr.app/auth/github/callback", elsewhere);

    // Not an origin: ignored, never trusted.
    const bad = try callback_url_at(arena, "https://dev.publr.app/x", &request, "github");
    try std.testing.expectEqualStrings(own, bad);
}

test "next must be a path on this site" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var flow: Flow = undefined;
    flow.init(&harness, arena_state.allocator());

    var system = harness.ctx(.system);
    try user_operations.seed_admin(&system);

    const begun = try flow.begin("/auth/trusting?next=//evil.test/");
    const path = try flow.callback(begun.state, "7:admin@example.com");
    const signed = try flow.get(path, begun.cookie);

    try std.testing.expectEqualStrings("/", signed.header("Location").?);
}

test "a provider read from the request signs in from the proxy's header alone" {
    // Refusals are what this checks: their warnings are expected.
    std.testing.log_level = .err;

    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var flow: Flow = undefined;
    flow.init(&harness, arena_state.allocator());
    flow.stand_in.providers = &sdk.provider.testing.all;

    var system = harness.ctx(.system);
    try user_operations.seed_admin(&system);

    const path = "/auth/forwarded?next=/admin/content";
    const refused = [_][]const u8{
        "",
        "x-test-identity: nobody\r\n",
        "x-test-identity: 9:eve@example.com\r\n",
    };

    for (refused) |lines| {
        const answer = try flow.get_with(path, "", lines);
        try std.testing.expectEqualStrings(refused_path, answer.header("Location").?);
    }

    const signed = try flow.get_with(path, "", "x-test-identity: 7:admin@example.com\r\n");
    try std.testing.expectEqual(@as(u16, 303), signed.status.code());
    try std.testing.expectEqualStrings("/admin/content", signed.header("Location").?);
    const session_cookie = signed.header("Set-Cookie").?;
    const session_prefix = identity_module.cookie_name ++ "=";
    try std.testing.expect(std.mem.startsWith(u8, session_cookie, session_prefix));

    // No callback: nothing comes back from a proxy.
    const callback_path = "/auth/forwarded/callback?state=a&code=b";
    try std.testing.expectEqual(@as(u16, 404), (try flow.get(callback_path, "")).status.code());
}

test "behind a proxy a session holds only while the header names its account" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var flow: Flow = undefined;
    flow.init(&harness, arena);
    flow.stand_in.providers = &sdk.provider.testing.all;

    var system = harness.ctx(.system);
    try user_operations.seed_admin(&system);

    const in: identity_operations.Input = .{
        .provider = "forwarded",
        .id = "7",
        .email = "admin@example.com",
        .verified = true,
    };
    var signing = identity_module.context(&flow.project, arena, .system);
    const ada = try registry.SDK.dispatch(&signing, identity_operations.SignIn, in);
    const cases = [_]struct {
        lines: []const u8,
        holds: bool,
    }{
        .{
            .lines = "x-test-identity: 7:admin@example.com\r\n",
            .holds = true,
        },
        .{
            .lines = "",
            .holds = false,
        },
        .{
            .lines = "x-test-identity: nobody\r\n",
            .holds = false,
        },
        .{
            .lines = "x-test-identity: 8:admin@example.com\r\n",
            .holds = false,
        },
    };

    for (cases) |case| {
        const head = try std.fmt.allocPrint(
            arena,
            "GET /admin HTTP/1.1\r\nHost: h\r\nCookie: {s}={s}\r\n{s}\r\n",
            .{ identity_module.cookie_name, ada.token, case.lines },
        );
        const parsed = try http.parse(head);
        const wire = parsed.complete;
        const request: http.Request = .{
            .inner = &wire,
            .body = "",
        };
        const on_site = try identity_module.identify_on_site(&request, arena, &flow.project);
        try std.testing.expect(on_site.session != null);

        const checked = identity_module.vouched_by_proxy(&request, arena, &flow.project, on_site);
        try std.testing.expectEqual(case.holds, checked.session != null);

        // Without a provider read from the request, nothing changes.
        var without = flow.stand_in;
        without.providers = &sdk.provider.testing.without_proxy;
        flow.project.sign_in_stand_in = &without;
        const plain = identity_module.vouched_by_proxy(&request, arena, &flow.project, on_site);
        flow.project.sign_in_stand_in = &flow.stand_in;
        try std.testing.expect(plain.session != null);
    }
}

test "a proxy's rule for organization members makes the account with the roles it names" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try user_operations.seed_admin(&system);

    const signing = identity_operations.SignIn;
    const editor: identity_operations.Input = .{
        .provider = "forwarded",
        .id = "21",
        .email = "new@example.com",
        .verified = true,
        .new_account_roles = &.{"editor"},
    };
    const made = try registry.SDK.dispatch(&system, signing, editor);
    try std.testing.expect(made.created);
    try std.testing.expectEqualStrings("editor", made.roles[0]);

    // No role: the account waits for an administrator.
    var waiting = editor;
    waiting.id = "22";
    waiting.email = "waiting@example.com";
    waiting.new_account_roles = &.{};
    const held = try registry.SDK.dispatch(&system, signing, waiting);
    try std.testing.expect(held.created);
    try std.testing.expectEqual(@as(usize, 0), held.roles.len);

    var no_such_role = editor;
    no_such_role.id = "23";
    no_such_role.email = "unknown@example.com";
    no_such_role.new_account_roles = &.{"nobody_role"};
    const invalid = registry.SDK.dispatch(&system, signing, no_such_role);
    try std.testing.expectError(error.Invalid, invalid);

    var unverified = editor;
    unverified.id = "24";
    unverified.email = "unverified@example.com";
    unverified.verified = false;
    const refused = registry.SDK.dispatch(&system, signing, unverified);
    try std.testing.expectError(error.BadCredentials, refused);

    // Only the system speaks for the proxy's rule.
    const admin = (try registry.SDK.dispatch(&system, user_operations.List, .{})).users[0];
    var as_admin = harness.ctx(.{
        .user = .{
            .id = admin.id,
            .roles = &.{"admin"},
        },
    });
    var asked = editor;
    asked.id = "25";
    asked.email = "asked@example.com";
    try std.testing.expectError(error.Denied, registry.SDK.dispatch(&as_admin, signing, asked));

    // An account that exists is linked as it is: the rule never changes its roles.
    var existing = editor;
    existing.id = "26";
    existing.email = "admin@example.com";
    existing.new_account_roles = &.{};
    const linked = try registry.SDK.dispatch(&system, signing, existing);
    try std.testing.expect(!linked.created);
    try std.testing.expectEqualStrings("admin", linked.roles[0]);
}

fn has(text: []const u8, part: []const u8) bool {
    return std.mem.indexOf(u8, text, part) != null;
}

test "a provider that asks sends a link that signs in once, from any browser" {
    std.testing.log_level = .err;

    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var flow: Flow = undefined;
    flow.init(&harness, arena_state.allocator());

    var system = harness.ctx(.system);
    try user_operations.seed_admin(&system);

    const asked = try flow.get("/auth/mailing?next=/admin/content", "");
    try std.testing.expectEqual(@as(u16, 200), asked.status.code());
    try std.testing.expect(has(asked.body, "name=\"value\""));

    const wrong = try flow.post("/auth/mailing", "", "value=not-an-email&next=/admin/content");
    try std.testing.expectEqual(@as(u16, 400), wrong.status.code());
    try std.testing.expect(flow.seen.sent == null);

    const body = "value=Admin%40Example.com&next=%2Fadmin%2Fcontent";
    const sent = try flow.post("/auth/mailing", "", body);
    try std.testing.expectEqual(@as(u16, 200), sent.status.code());
    try std.testing.expect(has(sent.body, "admin@example.com"));

    const link = flow.seen.sent.?.link;
    const code = flow.seen.sent.?.code;
    try std.testing.expect(std.mem.startsWith(u8, link, "http://h/auth/mailing/callback?code="));
    try std.testing.expect(std.mem.endsWith(u8, link, "&next=/admin/content"));

    // Opening the link uses nothing: a page with one button.
    const opened = try flow.get(link["http://h".len..], "");
    try std.testing.expectEqual(@as(u16, 200), opened.status.code());
    try std.testing.expect(opened.header("Set-Cookie") == null);

    const confirm = try std.fmt.allocPrint(flow.arena, "code={s}&next=/admin/content", .{code});
    const signed = try flow.post("/auth/mailing/callback", "", confirm);
    try std.testing.expectEqual(@as(u16, 303), signed.status.code());
    try std.testing.expectEqualStrings("/admin/content", signed.header("Location").?);
    try std.testing.expect(has(signed.header("Set-Cookie").?, identity_module.cookie_name ++ "="));

    const again = try flow.post("/auth/mailing/callback", "", confirm);
    try std.testing.expectEqualStrings(refused_path, again.header("Location").?);

    // Another site's form is refused.
    const head = "POST /auth/mailing/callback HTTP/1.1\r\nHost: h\r\nOrigin: http://evil\r\n\r\n";
    const parsed = try http.parse(head);
    const wire = parsed.complete;
    var foreign: http.Request = .{
        .inner = &wire,
        .body = confirm,
    };
    const refused = flow.app.handle(flow.arena, &foreign);
    try std.testing.expectEqual(@as(u16, 403), refused.status.code());
}

test "a link the plugin made signs in at once, and only once" {
    std.testing.log_level = .err;

    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var flow: Flow = undefined;
    flow.init(&harness, arena_state.allocator());

    var seeding = harness.ctx(.system);
    try user_operations.seed_admin(&seeding);

    // On the site's clock, as the link is used.
    var system = identity_module.context(&flow.project, flow.arena, .system);

    const made = try registry.SDK.dispatch(&system, identity_operations.links.SignInLink, .{
        .provider = "entering",
        .value = "admin@example.com",
    });
    const path = try std.fmt.allocPrint(flow.arena, "{s}&next=/admin", .{made.path});
    const signed = try flow.get(path, "");
    try std.testing.expectEqual(@as(u16, 303), signed.status.code());
    try std.testing.expectEqualStrings("/admin", signed.header("Location").?);

    const again = try flow.get(path, "");
    try std.testing.expectEqualStrings(refused_path, again.header("Location").?);

    // No button: nothing starts it.
    try std.testing.expectEqual(@as(u16, 404), (try flow.get("/auth/entering", "")).status.code());

    // A link made for one provider does not open another.
    const other = try registry.SDK.dispatch(&system, identity_operations.links.SignInLink, .{
        .provider = "entering",
        .value = "admin@example.com",
    });
    const elsewhere = try std.fmt.allocPrint(flow.arena, "code={s}", .{other.code});
    const crossed = try flow.post("/auth/mailing/callback", "", elsewhere);
    try std.testing.expectEqualStrings(refused_path, crossed.header("Location").?);
}

test "a passkey prompt's answer counts only with the challenge its cookie kept" {
    std.testing.log_level = .err;

    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var flow: Flow = undefined;
    flow.init(&harness, arena_state.allocator());

    var system = harness.ctx(.system);
    try user_operations.seed_admin(&system);

    const prompt = try flow.get("/auth/prompting?next=/admin", "");
    try std.testing.expectEqual(@as(u16, 200), prompt.status.code());
    try std.testing.expect(has(prompt.body, "data-passkey=\"get\""));
    try std.testing.expect(has(prompt.body, "passkey.js"));

    const set = prompt.header("Set-Cookie").?;
    const pair = set[0..std.mem.indexOfScalar(u8, set, ';').?];
    const verifier = pair[cookie_name.len + 1 + ids.len + 1 ..][0..verifier_len];
    var buffer: [round_trip.challenge_len]u8 = undefined;
    const challenge = round_trip.challenge_of(verifier, &buffer);
    const answer = "{{\"id\":\"pk1\",\"user_handle\":\"admin@example.com\"," ++
        "\"client_data\":\"{s}\",\"authenticator_data\":\"x\"}}";

    const forged = try std.fmt.allocPrint(flow.arena, "code=" ++ answer, .{"not-it"});
    const refused = try flow.post("/auth/prompting/callback", pair, forged);
    try std.testing.expectEqualStrings(failed_path, refused.header("Location").?);

    const good = try std.fmt.allocPrint(flow.arena, "code=" ++ answer, .{challenge});
    const signed = try flow.post("/auth/prompting/callback", pair, good);
    try std.testing.expectEqual(@as(u16, 303), signed.status.code());
    try std.testing.expectEqualStrings("/admin", signed.header("Location").?);

    // Without the cookie the prompt never happened here.
    const bare = try flow.post("/auth/prompting/callback", "", good);
    try std.testing.expectEqualStrings(refused_path, bare.header("Location").?);
}

test "the login page offers every way in but a link's, each with its way" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var seen: sdk.provider.testing.Seen = .{};
    const stand_in: sdk.context.SignInStandIn = .{
        .providers = &sdk.provider.testing.all,
        .context = &seen,
        .answer = &sdk.provider.testing.answer,
    };
    var ctx = harness.ctx(.system);
    ctx.sign_in_stand_in = &stand_in;

    const list = try providers.offered(&ctx);
    const expected = [_][2][]const u8{
        .{ "trusting", "redirect" },
        .{ "forwarded", "proxy" },
        .{ "mailing", "ask" },
        .{ "prompting", "browser" },
    };

    try std.testing.expectEqual(expected.len, list.len);

    for (expected, list) |want, got| {
        try std.testing.expectEqualStrings(want[0], got.name);
        try std.testing.expectEqualStrings(want[1], got.way);
    }
}
