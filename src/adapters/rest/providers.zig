//! `/auth/<provider>` and `/auth/<provider>/callback`: the core's side of signing in with
//! a provider. The first makes `state` and a PKCE pair, keeps them in a short cookie and
//! sends the browser to the provider; the second checks the state, runs the provider's
//! `exchange` (who the code stands for, within a short time), and turns that into a session
//! (or a link, for someone signed in).

const std = @import("std");
const sdk = @import("../../sdk.zig");
const registry = @import("../../server/registry.zig");
const identity_operations = @import("../../operations/identity.zig");
const identity_module = @import("identity.zig");
const rest_auth = @import("auth.zig");
const ids = @import("../../lib/id.zig");
const environment = @import("../../lib/environment.zig");
const sign_on_operations = @import("../../operations/sign_on.zig");
const http = @import("../../lib/http.zig");
const Project = @import("../../server/project.zig").Project;

const Error = http.Error;
const Request = http.Request;
const Response = http.Response;
const Context = http.Context;
const SignInProvider = sdk.provider.SignInProvider;
const Access = @import("../../sdk/plugin_access.zig").Access;
const exchange_step = @import("../../sdk/plugin/exchange.zig");
const base64 = std.base64.url_safe_no_pad;

pub const cookie_name = "publr_auth";
pub const cookie_lifetime_s = round_trip.cookie_lifetime_s;
pub const refused_path = "/admin/login?identity=refused";
/// The provider gave no answer in time, or an error: "Try again".
pub const failed_path = "/admin/login?identity=failed";
pub const verifier_len = round_trip.verifier_len;
pub const next_len_max = round_trip.next_len_max;
pub const callback_origin_variable = round_trip.callback_origin_variable;
const round_trip = @import("round_trip.zig");

/// How the routes run each provider's exchange: the grants its plugin was built with, and
/// how long it may take.
pub const Exchange = struct {
    access_of: *const fn (plugin: []const u8) ?*const Access,
    limit_ms: u32 = sdk.provider.exchange_ms_max,
};

/// The registry's: each plugin's built grants, `exchange_ms_max`.
pub const compiled: Exchange = .{
    .access_of = &registry.SDK.compiled_access,
};

/// The two routes over a provider list, so the registry's providers and a test's are the
/// same code. `register` adds `routes_count` routes.
pub fn Routes(comptime providers: []const SignInProvider, comptime exchange: Exchange) type {
    comptime std.debug.assert(exchange.limit_ms <= sdk.provider.exchange_ms_max);

    return struct {
        pub const routes_count: u32 = 2;

        pub fn register(router: *http.Router) void {
            std.debug.assert(router.routes_len < router.routes.len - routes_count);
            const before = router.routes_len;

            router.get("/auth/:provider", &start);
            router.get("/auth/:provider/callback", &callback);

            std.debug.assert(router.routes_len == before + routes_count);
        }

        fn start(request: *Request, response: *Response, ctx: *Context) Error!void {
            std.debug.assert(request.method() == .get or request.method() == .head);
            std.debug.assert(ctx.user_data != null);

            const arena = ctx.arena;
            const provider = offered(request, ctx) orelse return unknown(response);
            const wanted = http.Form.query_param(arena, request.query(), "next") orelse "/";
            const local = rest_auth.local_path(wanted) and wanted.len <= next_len_max;
            const next = if (local) wanted else "/";

            if (provider.from_request) |reading| {
                return from_request(request, response, ctx, provider, reading, next);
            }

            const authorize_url = provider.authorize_url orelse return unknown(response);
            const io = Project.of(ctx).io;
            const begun = try round_trip.begin(arena, io, request, cookie_name, next);
            const location = authorize_url(arena, .{
                .callback_url = try callback_url(arena, request, provider.name),
                .state = begun.state,
                .code_challenge = begun.challenge,
            }) catch return response.redirect(.see_other, refused_path);

            try response.set_header("Set-Cookie", begun.cookie);
            try response.set_header("Cache-Control", "no-store");
            try response.redirect(.see_other, location);
        }

        fn callback(request: *Request, response: *Response, ctx: *Context) Error!void {
            std.debug.assert(request.method() == .get or request.method() == .head);
            std.debug.assert(ctx.user_data != null);

            const arena = ctx.arena;
            const provider = offered(request, ctx) orelse return unknown(response);

            if (provider.from_request != null) {
                return unknown(response);
            }

            const project = Project.of(ctx);
            const cleared = try round_trip.cleared(arena, request, cookie_name);

            try response.set_header("Cache-Control", "no-store");

            const kept = round_trip.pending(request, arena, cookie_name) orelse {
                return refuse(response, cleared, "no sign-in cookie came back", null);
            };
            const query = request.query();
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

            var system = identity_module.context(project, arena, .system);
            const claims = exchange_step.run(
                &system,
                provider,
                exchange.access_of(provider.plugin),
                .{
                    .callback_url = try callback_url(arena, request, provider.name),
                    .code = code,
                    .code_verifier = kept.verifier,
                },
                exchange.limit_ms,
            ) catch return exchange_failed(response, cleared);
            const in: identity_operations.Input = .{
                .provider = provider.name,
                .id = claims.subject,
                .email = claims.email,
                .verified = claims.verified,
                .name = claims.name,
                .avatar = claims.avatar,
            };

            try settle(request, response, project, in, kept.next, cleared);
        }

        /// The route's provider, when it is declared and offered.
        fn offered(request: *const Request, ctx: *Context) ?*const SignInProvider {
            comptime std.debug.assert(providers.len <= sdk.provider.providers_max);

            const name = request.params.get("provider") orelse return null;

            std.debug.assert(name.len > 0);

            const provider = sdk.provider.find(providers, name) orelse return null;
            var reading = identity_module.context(Project.of(ctx), ctx.arena, .system);
            const offering = identity_operations.providers.available(&reading, provider) catch {
                return null;
            };

            return if (offering) provider else null;
        }
    };
}

/// A provider read from the request: the header the proxy in front set names the person,
/// and they are signed in at once, with no redirect and no exchange.
fn from_request(
    request: *Request,
    response: *Response,
    ctx: *Context,
    provider: *const SignInProvider,
    reading: sdk.provider.FromRequest,
    next: []const u8,
) Error!void {
    std.debug.assert(next.len > 0 and next[0] == '/');
    std.debug.assert(provider.from_request != null);

    const arena = ctx.arena;
    const project = Project.of(ctx);
    // Signing in through the proxy ends a sign-out (`signed_out_cookie_name`), whatever the
    // outcome: a refusal says so instead.
    const cleared = try identity_module.signed_out_cookie(request, arena, false);

    try response.set_header("Cache-Control", "no-store");

    const value = request.header(reading.header) orelse {
        return refuse(response, cleared, "the proxy's header is missing", null);
    };
    var system = identity_module.context(project, arena, .system);
    var asking: @import("../../sdk/plugin/context.zig").HostApi = .{
        .inner = &system,
    };
    const found = reading.read(asking.ctx(), value) catch |err| {
        return refuse(response, cleared, "reading the proxy's header", err);
    };
    const claims = found orelse {
        return refuse(response, cleared, "the proxy's header does not check out", null);
    };

    if (!std.mem.eql(u8, claims.provider, provider.name) or claims.subject.len == 0) {
        return refuse(response, cleared, "the proxy's header named another provider", null);
    }

    const decide = reading.organization_member orelse &no_organization_member;
    const new_account_roles = decide(asking.ctx(), claims) catch |err| {
        return refuse(response, cleared, "deciding what a new organization member gets", err);
    };

    try settle(request, response, project, .{
        .new_account_roles = new_account_roles,
        .provider = provider.name,
        .id = claims.subject,
        .email = claims.email,
        .verified = claims.verified,
        .name = claims.name,
        .avatar = claims.avatar,
    }, next, cleared);
}

/// A provider without a rule for new organization members: nobody gets an account by arriving.
fn no_organization_member(
    _: *@import("../../publr/ctx.zig").Ctx,
    claims: sdk.provider.Claims,
) sdk.Error!?[]const []const u8 {
    std.debug.assert(claims.provider.len > 0);
    std.debug.assert(claims.subject.len > 0);

    return null;
}

/// Someone signed in gains the identity; anyone else becomes the account it belongs to.
fn settle(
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
    const visitor = identity_module.identify(request, arena, project);
    var system = identity_module.context(project, arena, .system);

    system.visitor = @import("../apps/visitor.zig").of(project, request) orelse "";

    if (visitor.caller.user_id()) |user_id| {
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
    try response.redirect(.see_other, next);
}

fn unknown(response: *Response) Error!void {
    std.debug.assert(response.body.len == 0);
    std.debug.assert(refused_path.len > 0);

    try response.text(.not_found, "no such provider");
}

/// Back to the login form; the server's log says why, as the browser is never told.
fn refuse(response: *Response, cleared: []const u8, why: []const u8, err: ?anyerror) Error!void {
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
fn callback_url(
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

const test_providers = [_]SignInProvider{
    sdk.provider.testing.trusting,
    sdk.provider.testing.missing,
    sdk.provider.testing.forwarded,
};
const TestRoutes = Routes(
    &test_providers,
    compiled,
);

const Flow = struct {
    app: http.App,
    project: Project,
    arena: std.mem.Allocator,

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
        flow.app.user_data = &flow.project;
        TestRoutes.register(flow.app.router());

        std.debug.assert(flow.app.routes.routes_len == TestRoutes.routes_count);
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
        const on_site = identity_module.identify_on_site(&request, arena, &flow.project);
        try std.testing.expect(on_site.session != null);

        const checked = identity_module.vouched_by_proxy(
            &test_providers,
            &request,
            arena,
            &flow.project,
            on_site,
        );
        try std.testing.expectEqual(case.holds, checked.session != null);

        // Without a provider read from the request, nothing changes.
        const plain = identity_module.vouched_by_proxy(
            test_providers[0..2],
            &request,
            arena,
            &flow.project,
            on_site,
        );
        try std.testing.expect(plain.session != null);
    }
}

test "a proxy's rule for organization members makes the account with the roles it names" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try user_operations.seed_admin(&system);

    const sign_in = identity_operations.SignIn;
    const editor: identity_operations.Input = .{
        .provider = "forwarded",
        .id = "21",
        .email = "new@example.com",
        .verified = true,
        .new_account_roles = &.{"editor"},
    };
    const made = try registry.SDK.dispatch(&system, sign_in, editor);
    try std.testing.expect(made.created);
    try std.testing.expectEqualStrings("editor", made.roles[0]);

    // No role: the account waits for an administrator.
    var waiting = editor;
    waiting.id = "22";
    waiting.email = "waiting@example.com";
    waiting.new_account_roles = &.{};
    const held = try registry.SDK.dispatch(&system, sign_in, waiting);
    try std.testing.expect(held.created);
    try std.testing.expectEqual(@as(usize, 0), held.roles.len);

    var no_such_role = editor;
    no_such_role.id = "23";
    no_such_role.email = "unknown@example.com";
    no_such_role.new_account_roles = &.{"nobody_role"};
    const invalid = registry.SDK.dispatch(&system, sign_in, no_such_role);
    try std.testing.expectError(error.Invalid, invalid);

    var unverified = editor;
    unverified.id = "24";
    unverified.email = "unverified@example.com";
    unverified.verified = false;
    const refused = registry.SDK.dispatch(&system, sign_in, unverified);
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
    try std.testing.expectError(error.Denied, registry.SDK.dispatch(&as_admin, sign_in, asked));

    // An account that exists is linked as it is: the rule never changes its roles.
    var existing = editor;
    existing.id = "26";
    existing.email = "admin@example.com";
    existing.new_account_roles = &.{};
    const linked = try registry.SDK.dispatch(&system, sign_in, existing);
    try std.testing.expect(!linked.created);
    try std.testing.expectEqualStrings("admin", linked.roles[0]);
}
