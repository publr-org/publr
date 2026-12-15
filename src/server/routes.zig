const std = @import("std");
const base = @import("base.zig");
const auth = @import("../lib/auth.zig");
const rest = @import("../adapters/rest.zig");
const sdk = @import("../sdk.zig");
const registry = @import("registry.zig");
const heartbeat = @import("../operations/heartbeat.zig");
const http = @import("../lib/http.zig");
const admin = @import("../adapters/admin.zig");
const identity_module = @import("../adapters/rest/identity.zig");
const member_auth = @import("../adapters/rest/member_auth.zig");
const rest_auth = @import("../adapters/rest/auth.zig");
const rest_providers = @import("../adapters/rest/providers.zig");
const apps_adapter = @import("../adapters/apps.zig");
const media_adapter = @import("../adapters/media.zig");
const builtin = @import("builtin");
const operator = @import("operator.zig");
const apps_load = @import("apps_load.zig");
const update = if (builtin.os.tag == .wasi) void else @import("update.zig");
const remote = @import("remote.zig");
const clone = @import("clone/site.zig");
const agent_script = if (builtin.os.tag == .wasi) void else @import("agent_script.zig");
const oauth = if (builtin.os.tag == .wasi) void else @import("oauth.zig");
const mcp = if (builtin.os.tag == .wasi) void else @import("mcp.zig");
const plugin_routes = @import("plugin_routes.zig");
const plugin_hooks = @import("plugin_hooks.zig");

const Error = http.Error;
const Request = http.Request;
const Response = http.Response;
const Context = http.Context;

pub const Project = @import("project.zig").Project;
/// `/auth/<provider>` and its callback, for every provider a plugin declares.
pub const provider_routes = rest_providers;
/// `/_webhooks/<plugin>.<name>`, for every webhook a plugin declares.
pub const webhook_routes = @import("../adapters/rest/webhooks.zig").Receive(
    registry.webhooks,
    registry.webhook_owners,
);
/// What compiled-in plugins answer, under the prefixes they own.
pub const native_plugin_routes = plugin_routes.Routes(registry.plugin_routes);
/// What compiled-in plugins answer the CLI next to the server, behind the operator key.
pub const plugin_operator_commands = plugin_hooks.OperatorCommands(registry.operator_commands);
/// The paths compiled-in plugins hand to other servers on this machine; none in the browser
/// build, which reaches no other server.
pub const native_forwards = if (builtin.os.tag == .wasi)
    @import("forward.zig").Forwarding(&.{})
else
    @import("forward.zig").Forwarding(registry.forwards);

/// Signing in, out and up: the site's own accounts and the sign-in Publr shares.
fn register_auth(router: *http.Router) void {
    std.debug.assert(router.routes_len > 0);

    router.post("/api/auth/sign-in", &rest_auth.sign_in);
    router.post("/api/auth/sign-out", &rest_auth.sign_out);
    router.post("/api/auth/set-password", &rest_auth.set_password);
    router.post("/api/auth/sign-up", &member_auth.sign_up);
    router.post("/api/auth/reset", &member_auth.reset);
    router.get("/api/auth/session", &rest_auth.whoami);
    router.get("/auth/sign-on", &rest_auth.sign_on);
    router.post("/auth/sign-on", &rest_auth.sign_on);
}

pub fn register(router: *http.Router) void {
    std.debug.assert(router.routes_len == 0);

    // Before the core's own: a path another server answers goes there and back untouched.
    native_forwards.register(router);

    // On this computer, while a session runs, the address shows its branch.
    if (builtin.os.tag != .wasi) {
        router.use(&@import("branches/address.zig").showing);
    }

    // Then, so it runs last: under a base path, the addresses sent back get it.
    router.use(&base.under_base);
    // Then, so it runs after the rest: whatever they leave without a cache policy is private.
    router.use(&private_by_default);
    // With the admin on a host of its own: each host answers only what is its own.
    router.use(&@import("split.zig").split);
    // What the administrator's sandboxed frame sends is a visitor's; it reads the answers.
    router.use(&apps_adapter.framed.open_to_frame);
    native_plugin_routes.register(router);

    const first_core = router.routes_len;

    router.get("/api/health", &health);
    register_auth(router);
    // A CLI runs beside a native server only; the browser build carries no CLI.
    if (builtin.os.tag != .wasi) {
        router.post(operator.route, &operator.handle);
        router.post(apps_load.route, &apps_load.handle);
        router.post(remote.route, &remote.handle);
        register_moves(router);
        router.get(agent_script.route, &agent_script.handle);
        router.get(oauth.resource_route, app_first(oauth.resource));
        router.get(oauth.resource_mcp_route, app_first(oauth.resource));
        router.get(oauth.server_route, app_first(oauth.server));
        router.post(oauth.register_route, app_first(oauth.register));
        router.get(oauth.authorize_route, app_first(oauth.authorize));
        router.post(oauth.token_route, app_first(oauth.token));
        router.post(mcp.route, app_first(mcp.handle));
        router.get(mcp.route, app_first(mcp.refuse_stream));
        router.post(update.restart_route, &update.handle_restart);
        router.get(next_due_route, &next_due);
        // Behind a CDN that purges: what was published, for whatever purges it.
        router.get(apps_adapter.edge.published_route, &apps_adapter.edge.published);
        plugin_operator_commands.register(router);
    }

    provider_routes.register(router);
    webhook_routes.register(router);
    @import("../adapters/rest/links.zig").register(router);
    admin.register(router);
    media_adapter.register(router);
    rest.register(router);
    apps_adapter.register(router);

    const operator_routes: u32 = if (builtin.os.tag == .wasi)
        0
    else
        19 + plugin_operator_commands.routes_count;
    const fixed = 12 + operator_routes + provider_routes.routes_count +
        webhook_routes.routes_count + native_plugin_routes.routes_count -
        native_plugin_routes.streams_count;

    std.debug.assert(router.routes_len == fixed + admin.routes_count + apps_adapter.routes_count +
        media_adapter.routes_count);
    plugin_routes.assert_unshadowed(native_plugin_routes.shadowed(router, first_core));
}

/// What `publr clone` reads a site with and `publr push` sends a branch to.
fn register_moves(router: *http.Router) void {
    const before = router.routes_len;

    router.post(clone.pack_route, &clone.prepare);
    router.get(clone.pack_route, &clone.piece);
    router.get(clone.pack_progress_route, &clone.pack_progress);
    router.get(clone.size_route, &clone.size);
    @import("branches.zig").register(router);

    std.debug.assert(router.routes_len > before);
}

/// Router middleware: a response that did not choose a cache policy gets `private, no-store`,
/// so no shared cache (a CDN, a proxy) ever keeps it. Only what says it is public (built
/// pages, static islands, app assets) is cacheable; a response that forgets is per-user
/// by default, not everyone's, whatever the cache in front is configured to do.
pub fn private_by_default(
    request: *Request,
    response: *Response,
    ctx: *Context,
    next: http.Router.Next,
) anyerror!void {
    try next.run(request, response, ctx);

    if (response.header("Cache-Control") == null) {
        try response.set_header("Cache-Control", "private, no-store");
    }

    std.debug.assert(response.header("Cache-Control") != null);
}

/// An address an app may answer itself, as the Cloud dashboard signs Publr Desktop and the CLI in
/// to an account: the app's own page there, else its middleware, else core's answer.
fn app_first(comptime handler: anytype) http.Router.Handler {
    return &struct {
        fn handle(request: *Request, response: *Response, ctx: *Context) anyerror!void {
            std.debug.assert(ctx.user_data != null);
            std.debug.assert(request.path().len > 0);

            if (apps_adapter.own_page(request, ctx)) {
                return apps_adapter.dispatch(request, response, ctx);
            }

            if (try apps_adapter.middleware.first(request, response, ctx)) {
                return;
            }

            return handler(request, response, ctx);
        }
    }.handle;
}

pub fn register_static(router: *http.Router) void {
    std.debug.assert(router.routes_len == 0);

    router.get("/", &static_file);
    router.get("/*", &static_file);

    std.debug.assert(router.routes_len == 2);
}

fn static_file(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(ctx.user_data != null);

    const project = Project.of(ctx);
    const dir = project.static_dir orelse return response.text(.not_found, "Not Found");

    std.debug.assert(dir.len > 0);

    const cap = ctx.options.response_bytes_max;

    switch (try http.static.serve_file(dir, request.path(), response, ctx.arena, cap)) {
        .served => try response.set_header("Cache-Control", "no-cache"),
        .not_found => try response.text(.not_found, "Not Found"),
        .too_large => try response.text(.internal_server_error, "file too large for this server"),
    }
}

fn health(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(ctx.user_data != null);
    std.debug.assert(request.method() == .get or request.method() == .head);

    const project = Project.of(ctx);
    const identity = try identity_module.identify_or_answer(
        request,
        response,
        ctx.arena,
        project,
    ) orelse return;
    var sdk_ctx = identity_module.context(project, ctx.arena, identity.caller);

    const out = registry.SDK.dispatch(&sdk_ctx, heartbeat.Check, .{}) catch |err| {
        try response.text(.internal_server_error, @errorName(err));
        return;
    };

    try response.json(.ok, .{
        .version = out.version,
        .echo = out.echo,
        .caller = out.caller,
        .sync = project.sync_origin,
    });
}

pub const next_due_route = "/_publr/next_due";

/// `GET /_publr/next_due`, behind the operator key: when queued work is next due (ms), null
/// when nothing waits. A host that stops idle sites starts this one then.
fn next_due(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(ctx.user_data != null);
    std.debug.assert(request.method() == .get or request.method() == .head);

    const project = Project.of(ctx);

    if (!operator.authorized(request, project)) {
        return response.text(.forbidden, "Forbidden");
    }

    const store = @import("../store.zig");
    const jobs = store.job_queue.next_due(project.connection) catch null;
    const transitions = store.scheduled_changes.next_due(project.connection) catch null;
    const due = if (jobs != null and transitions != null)
        @min(jobs.?, transitions.?)
    else
        jobs orelse transitions;

    try response.json(.ok, .{
        .next_due = due,
    });
}

/// For tests: an offline app with every route, driven with raw request text.
pub const testing = struct {
    pub const Flow = struct {
        app: http.App,
        project: Project,
        arena: std.mem.Allocator,

        /// In place: the app keeps a pointer to `site`.
        pub fn init(flow: *Flow, project: Project, arena: std.mem.Allocator) void {
            std.debug.assert(project.connection.transaction_depth == 0);

            flow.* = .{
                .app = http.App.offline(.{}),
                .project = project,
                .arena = arena,
            };
            flow.app.user_data = &flow.project;
            register(flow.app.router());

            std.debug.assert(flow.app.routes.routes_len > 0);
        }

        pub fn head(flow: *Flow, comptime template: []const u8, args: anytype) ![]const u8 {
            std.debug.assert(template.len > 0);
            std.debug.assert(std.mem.endsWith(u8, template, "\r\n\r\n"));

            return std.fmt.allocPrint(flow.arena, template, args);
        }

        pub fn call(flow: *Flow, head_text: []const u8, body: []const u8) !http.Response {
            std.debug.assert(head_text.len > 0);
            std.debug.assert(std.mem.endsWith(u8, head_text, "\r\n\r\n"));

            const parsed = try http.parse(head_text);
            const wire = parsed.complete;
            var request: http.Request = .{
                .inner = &wire,
                .body = body,
            };

            return flow.app.handle(flow.arena, &request);
        }
    };
};

test "with no apps, / opens the admin and every other page is not found" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var flow: testing.Flow = undefined;
    flow.init(.{
        .connection = &harness.fixture.connection,
        .auth = &harness.auth,
        .io = std.testing.io,
    }, arena_state.allocator());

    const root = try flow.call("GET / HTTP/1.1\r\nHost: h\r\n\r\n", "");
    try std.testing.expectEqual(@as(u16, 303), root.status.code());
    try std.testing.expectEqualStrings("/admin", root.header("Location").?);

    const other = try flow.call("GET /about HTTP/1.1\r\nHost: h\r\n\r\n", "");
    try std.testing.expectEqual(@as(u16, 404), other.status.code());

    flow.project.apps_failed = true;

    const failed = try flow.call("GET / HTTP/1.1\r\nHost: h\r\n\r\n", "");
    try std.testing.expectEqual(@as(u16, 503), failed.status.code());
}

test "the admin's door: an account whose roles reach none of its operations stays out" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var flow: admin.Flow = .{
        .inner = undefined,
    };
    flow.inner.init(.{
        .connection = &harness.fixture.connection,
        .auth = &harness.auth,
        .io = std.testing.io,
    }, arena_state.allocator());

    const setup_body = "email=ada%40example.com&display_name=Ada&password=correct+horse+battery";
    _ = try flow.call("POST", "/admin/setup", setup_body);
    _ = try flow.call("POST", "/admin/logout", try std.fmt.allocPrint(
        arena_state.allocator(),
        "csrf={s}",
        .{flow.csrf_of((try flow.call("GET", "/admin/content", "")).body)},
    ));

    // A role no native code declares grants nothing: the account is an app's member.
    var system = harness.ctx(.system);
    const users = @import("../operations/user.zig");
    const member = try registry.SDK.dispatch(&system, users.Create, .{
        .email = "v@x.test",
        .display_name = "V",
        .roles = &.{"editor"},
        .password = "correct horse battery",
    });
    const connection = system.db;
    const stored = try @import("../store.zig").users.update(connection, member.user_id, "V", &.{
        "ghost",
    }, 0);

    try std.testing.expect(stored);
    flow.cookie = "";

    const refused = try flow.call(
        "POST",
        "/admin/login",
        "email=v%40x.test&password=correct+horse+battery",
    );
    const refusal = admin.auth_pages.wrong_credentials;

    try std.testing.expect(std.mem.indexOf(u8, refused.body, refusal) != null);
    try std.testing.expectEqualStrings("", flow.cookie);

    // Signed in elsewhere (an app's own sign-in), every admin URL sends it back.
    const api = try flow.inner.call(
        "POST /api/auth/sign-in HTTP/1.1\r\nHost: h\r\nOrigin: http://h\r\n" ++
            "Content-Type: application/json\r\nContent-Length: 0\r\n\r\n",
        "{\"email\":\"v@x.test\",\"password\":\"correct horse battery\"}",
    );
    const cookie = api.header("Set-Cookie").?;
    flow.cookie = cookie[0..std.mem.indexOfScalar(u8, cookie, ';').?];

    for ([_][]const u8{ "/admin", "/admin/content", "/admin/settings/users" }) |path| {
        const turned = try flow.call("GET", path, "");
        try std.testing.expectEqualStrings("/admin/login", turned.header("Location").?);
    }

    const login = try flow.call("GET", "/admin/login", "");
    try std.testing.expect(std.mem.indexOf(u8, login.body, refusal) == null);
}

test "the rail shows an editor Content, and an administrator Structure and Settings too" {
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

    const setup_body = "email=ada%40example.com&display_name=Ada&password=correct+horse+battery";
    _ = try flow.call("POST", "/admin/setup", setup_body);

    const structure = "href=\"/admin/structure\"";
    const settings = "href=\"/admin/settings\"";
    const administrator = try flow.call("GET", "/admin/content", "");
    try std.testing.expect(std.mem.indexOf(u8, administrator.body, settings) != null);
    const settings_page = try flow.call("GET", "/admin/settings/users", "");
    try std.testing.expect(std.mem.indexOf(u8, settings_page.body, structure) != null);

    var system = harness.ctx(.system);
    const users = @import("../operations/user.zig");
    _ = try registry.SDK.dispatch(&system, users.Create, .{
        .email = "ed@x.test",
        .display_name = "Ed",
        .roles = &.{"editor"},
        .password = "correct horse battery",
    });
    flow.cookie = "";
    _ = try flow.call("POST", "/admin/login", "email=ed%40x.test&password=correct+horse+battery");

    const editor = try flow.call("GET", "/admin/content", "");
    try std.testing.expectEqual(@as(u16, 200), editor.status.code());
    try std.testing.expect(std.mem.indexOf(u8, editor.body, structure) == null);
    try std.testing.expect(std.mem.indexOf(u8, editor.body, settings) == null);
}
