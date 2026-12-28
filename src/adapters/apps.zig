//! The apps: every request no other route took, sent to the app mounted where it asked
//! (its subdomain, else the longest path), then to that app's assets, islands or pages;
//! and the caching policy every app's response carries.

const std = @import("std");
const site_door = @import("apps/site_door.zig");
const jit = @import("publr_jit");
const http = @import("../lib/http.zig");
const state = @import("apps/state.zig");
const pages = @import("apps/pages.zig");
const api = @import("apps/api.zig");
const watched = @import("apps/live.zig");
pub const live_pages = watched;
const islands = @import("apps/islands.zig");
const assets = @import("apps/assets.zig");
const public = @import("apps/public.zig");
const kept_fonts = @import("apps/kept_fonts.zig");
const toolbar = @import("apps/toolbar.zig");
const shell = @import("apps/shell.zig");
pub const framed = @import("apps/framed.zig");
const Project = @import("../server/project.zig").Project;

pub const spec = @import("apps/spec.zig");
pub const context = @import("apps/context.zig");
pub const build = @import("apps/build.zig");
pub const rebuild = @import("apps/rebuild.zig");
pub const fill = @import("apps/fill.zig");
pub const waiting = @import("apps/waiting.zig");
pub const markers = @import("apps/markers.zig");
pub const middleware = @import("apps/middleware.zig");
pub const edge = @import("apps/edge.zig");
pub const artifacts = @import("apps/artifacts.zig");
pub const load = @import("apps/load.zig");
pub const tried = @import("apps/tried.zig");
pub const folder = @import("apps/folder.zig");
pub const provider_slots = @import("apps/provider_slots.zig");
pub const App = state.App;
pub const Options = state.Options;
pub const valid_options = state.valid_options;
pub const check_apps = state.check_apps;
pub const check_specs = state.check_specs;
pub const warnings_of = state.warnings_of;
pub const loaded_warnings = state.loaded_warnings;
pub const routes_count: u32 = 1;

const action_stream = @import("apps/action_stream.zig");
const Json = @import("../publr/operation.zig").Json;
const Request = http.Request;
const Response = http.Response;
const Error = http.Error;

pub fn register(router: *http.Router) void {
    std.debug.assert(router.routes_len < router.routes.len - routes_count);

    const before = router.routes_len;

    router.get(toolbar.toolbar_path, &toolbar.toolbar);
    router.not_found = &dispatch;

    // Taken as they arrive, so a form's files are never held whole.
    for (action_stream.patterns) |pattern| {
        router.stream(.post, pattern, &action_stream.stream);
    }

    std.debug.assert(router.routes_len == before + routes_count);
}

/// Whether the app at the request's host and path has a page at exactly that path, which
/// then answers in place of core's route.
pub fn own_page(request: *const Request, ctx: *http.Context) bool {
    std.debug.assert(ctx.user_data != null);
    std.debug.assert(request.path().len > 0);

    const project = Project.of(ctx);

    if (project.apps_failed) {
        return false;
    }

    const host = request.header("host") orelse "";
    const target = project.resolve(host, request.path()) orelse return false;
    const program = target.app.program orelse return false;
    const matched = program.match(target.path) orelse return false;

    return matched.slug == null;
}

/// Every request no other route took: the app mounted where it asked. With no app there,
/// `/` opens the admin and anything else is not found.
pub fn dispatch(request: *Request, response: *Response, ctx: *http.Context) anyerror!void {
    return dispatch_sent(request, response, ctx, null);
}

/// `dispatch`, for a call whose form brought files: kept already, handed to the operation.
pub fn dispatch_sent(
    request: *Request,
    response: *Response,
    ctx: *http.Context,
    sent: ?*@import("apps/action_files.zig").Sent,
) anyerror!void {
    std.debug.assert(ctx.user_data != null);
    std.debug.assert(request.path().len > 0);

    const path = request.path();
    const in_admin = std.mem.eql(u8, path, "/admin") or std.mem.startsWith(u8, path, "/admin/");

    if (in_admin and (request.method() == .get or request.method() == .head)) {
        return @import("admin.zig").missing(request, response, ctx);
    }

    const project = Project.of(ctx);

    if (project.apps_failed) {
        return pages.unavailable(response, project.apps_reason);
    }

    // `/about/` is `/about`: a site moved here keeps its old links and search results.
    if (try slash_redirect(project, request, response)) {
        return;
    }

    const host = request.header("host") orelse "";
    const resolved = project.resolve(host, request.path()) orelse {
        if (try project.moved(ctx.arena, host, request.path())) |location| {
            const reading = request.method() == .get or request.method() == .head;

            return response.redirect(if (reading) .moved_permanently else .found, location);
        }

        if (std.mem.eql(u8, request.path(), "/")) {
            return response.redirect(.see_other, "/admin");
        }

        return response.text(.not_found, "Not Found");
    };
    const languages = try @import("apps/languages.zig").read(project, ctx.arena);
    const target = languages.locate(resolved);

    // The app's own scripts and styles go out to anyone: the sign-in page may need them.
    // A font from its `public/` waits for the door, as its other public files do.
    const kept_font = std.mem.startsWith(u8, target.path, kept_fonts.prefix);

    if (std.mem.startsWith(u8, target.path, assets.prefix) and !kept_font) {
        return assets.serve(target.app, target.path, request, response, ctx);
    }

    const door = try site_door.door(project, ctx.arena, request, response);

    if (door == .answered) {
        return;
    }

    // Whatever answers below sets its own cache policy; a site not open keeps every one
    // private all the same.
    defer if (door == .private) site_door.keep_private(response) catch |err| {
        std.log.warn("site access: answer not kept private: {t}", .{err});
    };

    if (kept_font) {
        return public.serve_kept(target.app, target.path, request, response, ctx);
    }

    if (std.mem.startsWith(u8, target.path, api.actions_prefix)) {
        return api.call(project, target, request, response, ctx, sent);
    }

    if (std.mem.startsWith(u8, target.path, islands.islands_prefix)) {
        try islands.island(project, target, request, response, ctx);
    } else if (std.mem.eql(u8, target.path, watched.prefix)) {
        try watched.watch(project, target, request, response, ctx);
    } else {
        const choice = @import("apps/language_choice.zig");

        if (try choice.redirect(project, languages, target, request, response)) {
            return;
        }

        try choice.remember(project, languages, target, request, response);
        try pages.dispatch(project, target, request, response, ctx);
        try choice.vary(languages, target, request, response);
    }
}

/// A page asked for with a trailing slash is sent, for good, to its address without it.
fn slash_redirect(project: *const Project, request: *Request, response: *Response) !bool {
    std.debug.assert(request.path().len > 0);
    std.debug.assert(project.base.len == 0 or project.base[0] == '/');

    const path = request.path();
    const reading = request.method() == .get or request.method() == .head;

    // `/_islands/`, `/_app/`: Publr's own addresses, some of them a folder on purpose.
    const own = std.mem.startsWith(u8, path, "/_");

    if (!reading or own or path.len < 2 or path[path.len - 1] != '/') {
        return false;
    }

    const trimmed = std.mem.trimEnd(u8, path, "/");
    const asked = request.query();
    const page = if (trimmed.len > 0) trimmed else "/";
    const mark = if (asked.len > 0) "?" else "";
    const location = try std.mem.concat(response.arena, u8, &.{ project.base, page, mark, asked });

    try response.redirect(.moved_permanently, location);

    return true;
}

/// Where the bytes of a response came from, written as `X-Publr-Served` and deciding the
/// cache policy: a file the build wrote is `public, no-cache` (every use revalidates,
/// cheaply, by ETag); an asset from memory is kept an hour, or a year when fingerprinted;
/// a render is `no-store`. An island's `cache` relaxes the first and last into a max-age.
pub const Served = enum { file, memory, render };

pub const Cache = struct {
    max_age: u32 = 0,
};

pub fn serve_as(response: *Response, app: *const App, served: Served) Error!void {
    std.debug.assert(app.css.len > 0);
    std.debug.assert(response.body.len == 0);

    try serve(response, app, served, .{});
}

pub fn serve(response: *Response, app: *const App, served: Served, cache: Cache) Error!void {
    std.debug.assert(app.css.len > 0);
    std.debug.assert(cache.max_age <= 365 * 24 * 60 * 60);

    try response.set_header("X-Publr-Served", @tagName(served));

    if (app.options.dev) {
        return response.set_header("Cache-Control", "no-store");
    }

    const value = switch (served) {
        .file => if (cache.max_age == 0)
            "public, no-cache"
        else
            try std.fmt.allocPrint(response.arena, "public, max-age={d}", .{cache.max_age}),
        .memory => if (cache.max_age == 0)
            "public, max-age=3600"
        else
            try std.fmt.allocPrint(response.arena, "public, max-age={d}, immutable", .{
                cache.max_age,
            }),
        .render => if (cache.max_age == 0)
            "no-store"
        else
            try std.fmt.allocPrint(response.arena, "private, max-age={d}", .{cache.max_age}),
    };

    try response.set_header("Cache-Control", value);

    // A CDN that purges on change keeps built files far longer than browsers do.
    if (served == .file and app.options.edge_max_age > 0) {
        const lifetime = try std.fmt.allocPrint(response.arena, "max-age={d}", .{
            app.options.edge_max_age,
        });

        try response.set_header("CDN-Cache-Control", lifetime);
    }

    // Whatever a CDN may keep is the app's at least: purged when the app's files change.
    if (served != .render and response.header("Cache-Tag") == null) {
        try edge.tag(response, app, response.arena, null);
    }
}

/// A built file with its `ETag`: a consumer that already holds these exact bytes gets
/// `304 Not Modified` and no body, which is what makes `no-cache` cheap.
pub fn serve_file(
    request: *const Request,
    response: *Response,
    app: *const App,
    status: http.Status,
    media_type: []const u8,
    bytes: []const u8,
    cache: Cache,
) Error!void {
    std.debug.assert(bytes.len > 0);
    std.debug.assert(media_type.len > 0);
    std.debug.assert(response.body.len == 0);

    try serve(response, app, .file, cache);

    if (try unchanged(request, response, bytes)) {
        return;
    }

    try response.set_body(status, media_type, bytes);
}

/// Tags the response with the `ETag` of `bytes` and, when the consumer already holds
/// them, turns it into `304 Not Modified` with no body: true when it did.
pub fn unchanged(request: *const Request, response: *Response, bytes: []const u8) Error!bool {
    std.debug.assert(response.status != .not_modified);
    std.debug.assert(bytes.len <= std.math.maxInt(u32));

    const hash = std.hash.Fnv1a_64.hash(bytes);
    const tag = try std.fmt.allocPrint(response.arena, "\"{x:0>16}\"", .{hash});

    try response.set_header("ETag", tag);

    // A copy made for an administrator's frame carries the guard the held one may lack.
    if (std.mem.eql(u8, response.header("Content-Security-Policy") orelse "", shell.policy)) {
        return false;
    }

    const held = request.header("if-none-match") orelse return false;

    if (std.mem.indexOf(u8, held, tag) == null) {
        return false;
    }

    response.status = .not_modified;
    response.body = "";

    return true;
}

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(state);
    std.testing.refAllDecls(pages);
    std.testing.refAllDecls(shell);
    std.testing.refAllDecls(framed);
    std.testing.refAllDecls(islands);
    std.testing.refAllDecls(assets);
    std.testing.refAllDecls(rebuild);
    std.testing.refAllDecls(markers);
    std.testing.refAllDecls(@import("apps/rebuild_tests.zig"));
    std.testing.refAllDecls(middleware);
    std.testing.refAllDecls(edge);
    std.testing.refAllDecls(tried);
    std.testing.refAllDecls(public);
    std.testing.refAllDecls(kept_fonts);
    std.testing.refAllDecls(@import("apps/imported.zig"));
    std.testing.refAllDecls(toolbar);
    std.testing.refAllDecls(@import("apps/design.zig"));
    std.testing.refAllDecls(@import("apps/block_css.zig"));
}

const sdk = @import("../sdk.zig");
const registry = @import("../server/registry.zig");
const access_operations = @import("../operations/access.zig");
const routes = @import("../server/routes.zig");
const deps = @import("../lib/deps.zig");
const record_operations = @import("../operations/record.zig");
const content_type_operations = @import("../operations/content_type.zig");
const content_type = @import("../model/content_type.zig");

/// A database holding the fixture apps' public `post` type, every fixture app loaded over
/// it, and an offline server with every route mounted. `app` is the one at the root. Other
/// adapters' tests that need the fixture apps use it too.
pub const Harness = struct {
    inner: sdk.testing.Harness,
    index: deps.Index,
    apps: [spec.all.len]App,
    app: *App,
    flow: routes.testing.Flow,
    arena_state: std.heap.ArenaAllocator,
    /// Where the apps build unless a test names a folder: never the repository's `output/`.
    scratch: std.testing.TmpDir,

    pub fn init(harness: *Harness, given: Options) !void {
        std.debug.assert(given.output_dir.len > 0);
        std.debug.assert(given.base_url.len > 0);

        try harness.inner.init();
        errdefer harness.inner.deinit();

        harness.arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer harness.arena_state.deinit();

        harness.scratch = std.testing.tmpDir(.{});
        errdefer harness.scratch.cleanup();

        const connection = &harness.inner.fixture.connection;
        const now_ms = sdk.context.wall_clock_ms(std.testing.io);
        const arena = harness.arena_state.allocator();
        var options = given;

        options.apps_dir = "fixtures/apps";

        if (std.mem.eql(u8, options.output_dir, state.output_dir_default)) {
            const scratch = harness.scratch.dir;

            options.output_dir = try scratch.realPathFileAlloc(std.testing.io, ".", arena);
        }

        harness.index = try deps.Index.open(connection, .{
            .quiet_ms = deps.quiet_ms,
        });
        try harness.load(now_ms, options);
        errdefer harness.unload();

        harness.flow.init(.{
            .connection = connection,
            .auth = &harness.inner.auth,
            .io = std.testing.io,
            .apps = &harness.apps,
            .domain = @import("../model/app.zig").domain_of(options.base_url),
        }, harness.arena_state.allocator());

        const post = try content_type.encode(arena, content_type.test_post);
        var system = harness.inner.ctx(.system);

        system.now_ms = now_ms;
        try registry.SDK.bootstrap(&system);
        _ = try registry.SDK.dispatch(&system, content_type_operations.Create, .{
            .definition = try content_type.read(system.arena, post),
        });
    }

    fn load(harness: *Harness, now_ms: i64, options: Options) !void {
        std.debug.assert(spec.all.len > 0);
        std.debug.assert(now_ms >= 0);

        var loaded: u32 = 0;
        errdefer for (harness.apps[0..loaded]) |*app| app.deinit();

        for (spec.all, &harness.apps) |*app_spec, *app| {
            const gpa = std.testing.allocator;

            try app.init(app_spec, gpa, std.testing.io, &harness.index, now_ms, options);
            loaded += 1;
        }

        harness.app = &harness.apps[0];

        for (&harness.apps) |*app| {
            if (std.mem.eql(u8, app.spec.name, "www")) {
                harness.app = app;
            }
        }
    }

    /// The app named `name`.
    pub fn app_named(harness: *Harness, name: []const u8) *App {
        std.debug.assert(name.len > 0);

        for (&harness.apps) |*app| {
            if (std.mem.eql(u8, app.spec.name, name)) {
                return app;
            }
        }

        unreachable;
    }

    /// `html` with its class names read back as `app`'s classes.
    pub fn decoded(harness: *Harness, app: *const App, html: []const u8) ![]const u8 {
        std.debug.assert(app.css.len > 0);

        return jit.book.decode(&app.book, harness.arena_state.allocator(), html);
    }

    fn unload(harness: *Harness) void {
        std.debug.assert(harness.apps.len == spec.all.len);
        std.debug.assert(harness.app.css.len > 0);

        for (&harness.apps) |*app| {
            app.deinit();
        }
    }

    pub fn deinit(harness: *Harness) void {
        std.debug.assert(harness.flow.project.apps.len == spec.all.len);

        harness.unload();
        harness.scratch.cleanup();
        harness.arena_state.deinit();
        harness.inner.deinit();
    }

    pub fn get(harness: *Harness, path: []const u8) !http.Response {
        const head = try harness.flow.head("GET {s} HTTP/1.1\r\nHost: h\r\n\r\n", .{path});

        return harness.flow.call(head, "");
    }

    /// A live post; its slug comes from the title.
    pub fn publish(harness: *Harness, title: []const u8) ![]const u8 {
        std.debug.assert(title.len > 0);
        std.debug.assert(title.len < 200);

        var system = harness.inner.ctx(.system);
        system.now_ms = sdk.context.wall_clock_ms(std.testing.io);

        const document = try std.fmt.allocPrint(
            harness.arena_state.allocator(),
            "{{\"title\":\"{s}\"}}",
            .{title},
        );
        const created = try registry.SDK.dispatch(&system, record_operations.Create, .{
            .type = "post",
            .document = try Json.from_text(harness.arena_state.allocator(), document),
        });
        _ = try registry.SDK.dispatch(&system, record_operations.Publish, .{
            .id = created.id,
        });

        return created.slug.?;
    }
};

/// `sheet` has a rule for each of `class`'s declarations, by the names `app`'s book gives
/// them.
fn styles(sheet: []const u8, app: *const App, class: []const u8) bool {
    const id = app.book.class_id(class) orelse return false;
    const atoms = app.book.atoms_of(id);

    std.debug.assert(atoms.len > 0);

    for (atoms) |atom| {
        if (!names_rule(sheet, app.book.atom_names[atom])) return false;
    }

    return true;
}

fn names_rule(sheet: []const u8, name: []const u8) bool {
    var buffer: [64]u8 = undefined;

    std.debug.assert(name.len < buffer.len - 2);

    for ([_]u8{ '{', ',', ')', ':', ' ' }) |after| {
        const selector = std.fmt.bufPrint(&buffer, ".{s}{c}", .{ name, after }) catch unreachable;

        if (contains(sheet, selector)) {
            return true;
        }
    }

    return false;
}

fn contains(text: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, text, needle) != null;
}

test "unbuilt: the app's routes render now, and the app's 404 page answers the rest" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    const slug = try harness.publish("Hello <site>");
    try std.testing.expectEqualStrings("hello-site", slug);

    const home = try harness.get("/");
    try std.testing.expectEqual(@as(u16, 200), home.status.code());
    try std.testing.expectEqualStrings("render", home.header("X-Publr-Served").?);
    try std.testing.expectEqualStrings("no-store", home.header("Cache-Control").?);
    try std.testing.expect(contains(home.body, "<title>Publr</title>"));
    try std.testing.expect(contains(home.body, "<style>"));
    // Fetched only for someone signed in; everyone else keeps the build's own copy.
    const placeholder = "<publr-island src=\"/_islands/signed-in\" credentials " ++
        "if=\"signedIn\" prerendered>";
    try std.testing.expect(contains(home.body, placeholder));
    try std.testing.expect(contains(home.body, "islands.condition('signedIn'"));
    try std.testing.expect(contains(home.body, "Hello &lt;site&gt;"));

    const page = try harness.get("/posts/hello-site");
    try std.testing.expectEqual(@as(u16, 200), page.status.code());
    const page_text = try harness.decoded(harness.app, page.body);

    try std.testing.expect(contains(page_text, "sm:text-5xl\">Hello &lt;site&gt;</h1>"));
    try std.testing.expect(contains(page.body, "<code>hello-site</code>"));

    // A moved site's old addresses end in a slash: sent on to the page, for good.
    const slashed = try harness.get("/posts/hello-site/?ref=old");
    try std.testing.expectEqual(@as(u16, 301), slashed.status.code());
    try std.testing.expectEqualStrings("/posts/hello-site?ref=old", slashed.header("Location").?);

    const missing = try harness.get("/posts/nope");
    try std.testing.expectEqual(@as(u16, 404), missing.status.code());
    try std.testing.expect(contains(missing.body, "Nothing lives at this address."));

    const favicon = try harness.get("/favicon.ico");
    try std.testing.expectEqual(@as(u16, 404), favicon.status.code());
    try std.testing.expect(!contains(favicon.body, "<html"));

    const live = try harness.get("/visit");
    try std.testing.expectEqual(@as(u16, 200), live.status.code());
    const live_text = try harness.decoded(harness.app, live.body);

    try std.testing.expect(contains(live_text, "hover:text-accent\">Sign in</a>"));
    try std.testing.expect(!contains(live.body, "/_islands/signed-in"));
}

const middleware_testing = struct {
    fn run(request: *middleware.Request) anyerror!?middleware.Response {
        std.debug.assert(request.path().len > 0);

        if (std.mem.eql(u8, request.path(), "/go")) {
            const to = request.query("to") orelse "/";

            return request.redirect(request.print("https://elsewhere.test{s}", .{to}));
        }

        if (request.starts_with("/members") and request.user() == null) {
            return request.redirect("/login");
        }

        if (std.mem.eql(u8, request.path(), "/oauth/authorize")) {
            return request.respond(200, "the app's own sign-in");
        }

        if (std.mem.eql(u8, request.path(), "/count")) {
            const listed = try request.call(record_operations.List, .{
                .type = "post",
            });

            return request.json(.{
                .method = request.method(),
                .posts = listed.records.len,
                .nickname = try request.user_field("profile.nickname"),
            });
        }

        return null;
    }
};

test "a font a page names is kept a year under its hash, and never stale once it changed" {
    const io = std.testing.io;
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();

    const arena = harness.arena_state.allocator();
    const app = harness.app;
    const fonts = try std.fmt.allocPrint(arena, "{s}/public/fonts", .{app.spec.folder});
    const file = try std.fmt.allocPrint(arena, "{s}/serif.woff2", .{fonts});

    try scratch.dir.createDirPath(io, fonts);
    try scratch.dir.writeFile(io, .{
        .sub_path = file,
        .data = "one",
    });
    app.options.apps_dir = try scratch.dir.realPathFileAlloc(io, ".", arena);
    app.fonts = try kept_fonts.read(std.testing.allocator, io, try app.public_dir(arena));

    try std.testing.expectEqual(@as(usize, 1), app.fonts.len);

    const address = try std.fmt.allocPrint(arena, "/_app/public/{s}/fonts/serif.woff2", .{
        &app.fonts[0].hash,
    });
    const kept = try harness.get(address);
    const immutable = "public, max-age=31536000, immutable";

    try std.testing.expectEqual(.ok, kept.status);
    try std.testing.expectEqualStrings("one", kept.body);
    try std.testing.expectEqualStrings(immutable, kept.header("Cache-Control").?);

    // `nested.publr` preloads it by its plain address.
    try std.testing.expect(contains((try harness.get("/nested")).body, address));

    try scratch.dir.writeFile(io, .{
        .sub_path = file,
        .data = "two",
    });

    const changed = try harness.get(address);

    try std.testing.expectEqualStrings("two", changed.body);
    try std.testing.expectEqualStrings("no-store", changed.header("Cache-Control").?);

    const plain = try harness.get("/fonts/serif.woff2");

    try std.testing.expectEqualStrings("public, max-age=60", plain.header("Cache-Control").?);
    try std.testing.expectEqual(.not_found, (try harness.get("/_app/public/x/a.woff2")).status);
}

test "a public file is kept like a built page, then revalidated by its ETag" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    const logo = try harness.get("/logo.svg");
    try std.testing.expectEqual(@as(u16, 200), logo.status.code());
    try std.testing.expectEqualStrings("file", logo.header("X-Publr-Served").?);
    try std.testing.expectEqualStrings(
        "public, max-age=60",
        logo.header("Cache-Control").?,
    );
    try std.testing.expect(logo.body.len > 0);

    const tag = logo.header("ETag").?;
    const held = try harness.flow.head(
        "GET /logo.svg HTTP/1.1\r\nHost: h\r\nIf-None-Match: {s}\r\n\r\n",
        .{tag},
    );
    const not_modified = try harness.flow.call(held, "");
    try std.testing.expectEqual(@as(u16, 304), not_modified.status.code());
    try std.testing.expectEqual(@as(usize, 0), not_modified.body.len);

    const stale = try harness.flow.head(
        "GET /logo.svg HTTP/1.1\r\nHost: h\r\nIf-None-Match: \"0000000000000000\"\r\n\r\n",
        .{},
    );
    const changed = try harness.flow.call(stale, "");
    try std.testing.expectEqual(@as(u16, 200), changed.status.code());
    try std.testing.expectEqualStrings(logo.body, changed.body);
}

test "middleware answers before the site, or lets the request through" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    harness.app.middleware = &middleware_testing.run;
    _ = try harness.publish("Hello");

    const away = try harness.get("/go?to=/docs");
    try std.testing.expectEqual(@as(u16, 303), away.status.code());
    try std.testing.expectEqualStrings("https://elsewhere.test/docs", away.header("Location").?);
    try std.testing.expectEqualStrings("private, no-store", away.header("Cache-Control").?);

    const guarded = try harness.get("/members/area");
    try std.testing.expectEqualStrings("/login", guarded.header("Location").?);

    // It runs operations as the visitor, and sees every method, not only GET.
    const head = try harness.flow.head("POST /count HTTP/1.1\r\nHost: h\r\n\r\n", .{});
    const counted = try harness.flow.call(head, "");
    const expected = "{\"method\":\"POST\",\"posts\":1,\"nickname\":null}";

    try std.testing.expectEqualStrings(expected, counted.body);

    // The addresses tools sign in through are the app's first, core's when it is silent.
    const own = try harness.get("/oauth/authorize?client_id=publr-cli");
    try std.testing.expectEqualStrings("the app's own sign-in", own.body);

    const core = try harness.get("/.well-known/oauth-authorization-server");
    try std.testing.expectEqual(@as(u16, 200), core.status.code());
    try std.testing.expect(std.mem.indexOf(u8, core.body, "authorization_endpoint") != null);

    // Silence: the site as usual.
    const home = try harness.get("/");
    try std.testing.expectEqual(@as(u16, 200), home.status.code());
    try std.testing.expectEqualStrings("render", home.header("X-Publr-Served").?);
}

test "a type the site does not have is an empty collection, and its entry a 404" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    const arena = harness.arena_state.allocator();
    const ctx: context.Context = .{
        .arena = arena,
        .project = &harness.flow.project,
        .app = harness.app,
    };
    const none = try ctx.query("nope", .{});
    try std.testing.expectEqual(@as(usize, 0), none.len);
    try std.testing.expectError(error.EntryNotFound, ctx.entry("nope", "x"));

    const home = try harness.get("/");
    try std.testing.expectEqual(@as(u16, 200), home.status.code());
}

test "a taxonomy's live terms are a collection, a record's terms its references, both followed" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    const arena = harness.arena_state.allocator();
    var system = harness.inner.ctx(.system);
    const taxonomies = @import("../operations/taxonomy.zig");
    const terms = @import("../operations/term.zig");

    for ([_][]const u8{
        \\{"handle":"section","name":"Section","public":true,"title_field":"name",
        \\ "fields":[{"name":"name","label":"Name","kind":"string",
        \\ "validation":{"required":true}},
        \\ {"name":"slug","label":"Slug","kind":"slug","options":{"source":"name"}}]}
        ,
        \\{"handle":"desk","name":"Desk","title_field":"name",
        \\ "fields":[{"name":"name","label":"Name","kind":"string"}]}
        ,
    }) |text| {
        _ = try registry.SDK.dispatch(&system, taxonomies.Create, .{
            .definition = try content_type.read(system.arena, text),
        });
    }

    const starters = try terms.published(&system, .{
        .taxonomy = "section",
        .document = .example_of("{\"name\":\"Starters\"}"),
    });
    const mains = try registry.SDK.dispatch(&system, terms.Create, .{
        .taxonomy = "section",
        .document = .example_of("{\"name\":\"Mains\"}"),
    });
    const cold = try terms.published(&system, .{
        .taxonomy = "desk",
        .document = .example_of("{\"name\":\"Cold\"}"),
    });

    var read: context.Deps = .{
        .arena = arena,
        .app = harness.app.spec.name,
    };
    var page: context.Context = .{
        .arena = arena,
        .project = &harness.flow.project,
        .app = harness.app,
        .deps = &read,
    };

    // A visitor's collection holds the live term alone, and the page follows the taxonomy.
    const listed = try page.query("section", .{});
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqualStrings("Starters", listed[0].title);
    try std.testing.expectEqualStrings("section", listed[0].type);
    try std.testing.expectEqualStrings("starters", listed[0].slug.?);
    try std.testing.expectEqual(@as(usize, 0), (try page.query("desk", .{})).len);

    const keys = try read.checked();
    try std.testing.expect(holds_key(keys, "taxonomy:section"));
    try std.testing.expect(holds_key(keys, "terms"));

    const by_slug = try page.entry("section", "starters");
    try std.testing.expectEqualStrings(starters.id, by_slug.id);

    // Followed by id: the live term read (and followed), the draft left out, the Private
    // one standing in place.
    const followed = try page.references(&.{ starters.id, mains.id, cold.id });
    try std.testing.expectEqual(@as(usize, 2), followed.len);
    try std.testing.expectEqualStrings("Starters", followed[0].title);
    try std.testing.expect(followed[1].restricted);
    try std.testing.expectEqualStrings("desk", followed[1].type);

    const one = try page.reference(&.{starters.id});
    try std.testing.expectEqualStrings("Starters", one.title);

    var buffer: [@import("../operations/project/changes.zig").key_len_max]u8 = undefined;
    const own = try @import("../operations/project/changes.zig").term_key(&buffer, starters.id);
    try std.testing.expect(holds_key(try read.checked(), own));
}

test "a term's entry carries its parent, when the reader reads the parent too" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    const arena = harness.arena_state.allocator();
    var system = harness.inner.ctx(.system);
    const taxonomies = @import("../operations/taxonomy.zig");
    const terms = @import("../operations/term.zig");

    _ = try registry.SDK.dispatch(&system, taxonomies.Create, .{
        .definition = try content_type.read(system.arena,
            \\{"handle":"aisle","name":"Aisle","public":true,"hierarchical":true,
            \\ "title_field":"name","fields":[{"name":"name","label":"Name","kind":"string",
            \\ "validation":{"required":true}},
            \\ {"name":"slug","label":"Slug","kind":"slug","options":{"source":"name"}}]}
        ),
    });

    const drinks = try terms.published(&system, .{
        .taxonomy = "aisle",
        .document = .example_of("{\"name\":\"Drinks\"}"),
    });
    const juice = try terms.published(&system, .{
        .taxonomy = "aisle",
        .document = .example_of("{\"name\":\"Juice\"}"),
        .parent = drinks.id,
    });
    const hidden = try registry.SDK.dispatch(&system, terms.Create, .{
        .taxonomy = "aisle",
        .document = .example_of("{\"name\":\"Hidden\"}"),
    });
    const tea = try terms.published(&system, .{
        .taxonomy = "aisle",
        .document = .example_of("{\"name\":\"Tea\"}"),
        .parent = hidden.id,
    });

    var read: context.Deps = .{
        .arena = arena,
        .app = harness.app.spec.name,
    };
    var page: context.Context = .{
        .arena = arena,
        .project = &harness.flow.project,
        .app = harness.app,
        .deps = &read,
    };

    // The collection: a root has none, a term under a live one names it, a term under a
    // draft stands at the root, as GROQ's `parent` reads it.
    const listed = try page.query("aisle", .{});
    try std.testing.expectEqual(@as(usize, 3), listed.len);
    try std.testing.expect(listed_term(listed, drinks.id).parent == null);
    try std.testing.expectEqualStrings(drinks.id, listed_term(listed, juice.id).parent.?);
    try std.testing.expect(listed_term(listed, tea.id).parent == null);

    // The page follows the hidden parent, so its publishing rebuilds the page.
    var buffer: [@import("../operations/project/changes.zig").key_len_max]u8 = undefined;
    const above = try @import("../operations/project/changes.zig").term_key(&buffer, hidden.id);
    try std.testing.expect(holds_key(try read.checked(), above));

    // By slug and by reference, the same.
    try std.testing.expectEqualStrings(drinks.id, (try page.entry("aisle", "juice")).parent.?);
    try std.testing.expect((try page.entry("aisle", "tea")).parent == null);
    try std.testing.expectEqualStrings(drinks.id, (try page.reference(&.{juice.id})).parent.?);
    const followed = try page.references(&.{ drinks.id, tea.id });
    try std.testing.expect(followed[0].parent == null);
    try std.testing.expect(followed[1].parent == null);

    // Once the parent is live, the term sits under it.
    _ = try registry.SDK.dispatch(&system, terms.Publish, .{
        .id = hidden.id,
    });
    var fresh: context.Context = .{
        .arena = arena,
        .project = &harness.flow.project,
        .app = harness.app,
    };
    try std.testing.expectEqualStrings(hidden.id, (try fresh.entry("aisle", "tea")).parent.?);
}

/// The entry of `id` in a collection; the test fails without one.
fn listed_term(listed: []const context.Context.Entry, id: []const u8) context.Context.Entry {
    std.debug.assert(id.len > 0);

    for (listed) |entry| {
        if (std.mem.eql(u8, entry.id, id)) {
            return entry;
        }
    }

    @panic("no such term listed");
}

fn holds_key(keys: []const []const u8, key: []const u8) bool {
    std.debug.assert(key.len > 0);

    for (keys) |each| {
        if (std.mem.eql(u8, each, key)) {
            return true;
        }
    }

    return false;
}

test "a per-request render reads as the visitor, live records only; a shared one as nobody" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    const arena = harness.arena_state.allocator();
    var system = harness.inner.ctx(.system);
    var private = @import("../model.zig").content_type.test_post;
    private.handle = "note";
    private.name = "Note";
    private.public = false;
    const definition = try @import("../model.zig").content_type.encode(arena, private);
    const types = @import("../operations/content_type.zig");
    _ = try registry.SDK.dispatch(&system, types.Create, .{
        .definition = try content_type.read(system.arena, definition),
    });
    const live = try registry.SDK.dispatch(&system, record_operations.Create, .{
        .type = "note",
        .document = .example_of("{\"title\":\"Mine, live\",\"body\":\"x\"}"),
    });
    _ = try registry.SDK.dispatch(&system, record_operations.Publish, .{
        .id = live.id,
    });
    _ = try registry.SDK.dispatch(&system, record_operations.Create, .{
        .type = "note",
        .document = .example_of("{\"title\":\"Mine, draft\",\"body\":\"y\"}"),
    });

    const shared: context.Context = .{
        .arena = arena,
        .project = &harness.flow.project,
        .app = harness.app,
    };
    try std.testing.expectEqual(@as(usize, 0), (try shared.query("note", .{})).len);

    var visitor = shared;
    visitor.live = true;
    visitor.caller = .{
        .user = .{
            .id = "u_1",
            .roles = &.{"editor"},
        },
    };
    const seen = try visitor.query("note", .{});
    try std.testing.expectEqual(@as(usize, 1), seen.len);
    try std.testing.expectEqualStrings("Mine, live", seen[0].title);

    var nobody = shared;
    nobody.live = true;
    try std.testing.expectEqual(@as(usize, 0), (try nobody.query("note", .{})).len);
}

test "islands: a dynamic fragment is rendered per request and never kept, a static one is shared" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    _ = try harness.publish("One");

    const signed_in = try harness.get("/_islands/signed-in");
    try std.testing.expectEqual(@as(u16, 200), signed_in.status.code());
    // What it read, and as of which change: what a page watching it tells `/_live`.
    try std.testing.expect(contains(signed_in.body, "<template patchfor=\"signed-in\" " ++
        "data-revision=\""));
    try std.testing.expect(contains(signed_in.body, "data-reads=\""));

    // `/_live` is a WebSocket the server keeps; never answered on a timer's asking.
    const asked = try harness.get("/_live?since=0&keys=record:none");
    try std.testing.expectEqual(@as(u16, 503), asked.status.code());
    try std.testing.expectEqualStrings("no-store", asked.header("Cache-Control").?);
    try std.testing.expectEqualStrings("no-store", signed_in.header("Cache-Control").?);
    try std.testing.expectEqualStrings("Cookie, Origin", signed_in.header("Vary").?);

    var key: []const u8 = "";

    for (harness.app.pages().islands) |island| {
        if (!island.dynamic and std.mem.startsWith(u8, island.key, "latest-posts")) {
            key = island.key;
        }
    }

    try std.testing.expect(key.len > 0);

    const path = try std.fmt.allocPrint(harness.arena_state.allocator(), "/_islands/{s}", .{key});
    const latest = try harness.get(path);
    try std.testing.expectEqual(@as(u16, 200), latest.status.code());
    try std.testing.expectEqualStrings("*", latest.header("Access-Control-Allow-Origin").?);
    try std.testing.expect(contains(latest.body, ">One</a>"));

    const batch = try harness.get("/_islands/?keys=signed-in,clock");
    try std.testing.expectEqual(@as(u16, 200), batch.status.code());
    // Each fragment of a batch says what it read too, as one asked alone does.
    try std.testing.expect(contains(batch.body, "<template patchfor=\"signed-in\" " ++
        "data-revision=\""));
    try std.testing.expect(contains(batch.body, "<template patchfor=\"clock\""));

    const unknown = try harness.get("/_islands/nope");
    try std.testing.expectEqual(@as(u16, 404), unknown.status.code());

    // The batch's path never keeps a 404, with or without a query.
    for ([_][]const u8{ "/_islands/", "/_islands/?keys=," }) |bare_path| {
        const bare = try harness.get(bare_path);
        try std.testing.expectEqual(@as(u16, 404), bare.status.code());
        try std.testing.expectEqualStrings("no-store", bare.header("Cache-Control").?);
    }
}

/// A plugin's gate, as a test declares one: the site for members, a page for the rest.
fn members_only(delivery: *const sdk.delivery.Delivery) sdk.delivery.Error!sdk.delivery.Verdict {
    std.debug.assert(delivery.path.len > 0);

    if (delivery.visitor.user_id() != null) {
        return .private;
    }

    return .{
        .refuse = .{
            .status = 403,
            .body = "<p>Members only</p>",
        },
    };
}

test "delivery gates: members see the site, privately; everyone else the gate's answer" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    var system = harness.inner.ctx(.system);
    system.now_ms = sdk.context.wall_clock_ms(std.testing.io);
    try @import("../operations/user.zig").seed_admin(&system);
    _ = try harness.publish("Hidden");
    harness.flow.project.delivery_gates = &.{members_only};

    for ([_][]const u8{ "/", "/posts/hidden", "/nope", "/_islands/signed-in" }) |path| {
        const refused = try harness.get(path);
        try std.testing.expectEqual(@as(u16, 403), refused.status.code());
        try std.testing.expect(contains(refused.body, "Members only"));
        try std.testing.expect(!contains(refused.body, "Hidden"));
        try std.testing.expectEqualStrings("private, no-store", refused.header("Cache-Control").?);
    }

    // The app's assets and public files are never gated.
    const style = try harness.get("/_app/app.css");
    try std.testing.expectEqual(@as(u16, 200), style.status.code());
    const logo = try harness.get("/logo.svg");
    try std.testing.expectEqual(@as(u16, 200), logo.status.code());

    const login_head = "POST /api/auth/sign-in HTTP/1.1\r\nHost: h\r\nOrigin: http://h\r\n" ++
        "Content-Length: 0\r\n\r\n";
    const signed = try harness.flow.call(
        login_head,
        "{\"email\":\"admin@example.com\",\"password\":\"correct horse battery\"}",
    );
    const cookie = signed.header("Set-Cookie").?;
    const pair = cookie[0..std.mem.indexOfScalar(u8, cookie, ';').?];
    const template = "GET /posts/hidden HTTP/1.1\r\nHost: h\r\nCookie: {s}\r\n\r\n";
    const member = try harness.flow.call(try harness.flow.head(template, .{pair}), "");
    try std.testing.expectEqual(@as(u16, 200), member.status.code());
    try std.testing.expect(contains(member.body, "Hidden"));
    try std.testing.expectEqualStrings("private, no-store", member.header("Cache-Control").?);

    harness.flow.project.delivery_gates = &.{};
    const open = try harness.get("/posts/hidden");
    try std.testing.expectEqual(@as(u16, 200), open.status.code());
}

/// A share link's gate, as a test declares one: whoever carries the pass, as a cookie or a
/// header, sees the site privately, signed in or not.
fn pass_holders(delivery: *const sdk.delivery.Delivery) sdk.delivery.Error!sdk.delivery.Verdict {
    std.debug.assert(delivery.path.len > 0);

    const sent = delivery.cookie("share_pass") orelse delivery.header("x-share-pass") orelse "";

    if (std.mem.eql(u8, sent, "letmein")) {
        return .private;
    }

    return .{
        .refuse = .{
            .status = 403,
            .body = "<p>Ask for a link</p>",
        },
    };
}

test "delivery gates read the request's cookies and headers: a pass opens the site" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    _ = try harness.publish("Shared");
    harness.flow.project.delivery_gates = &.{pass_holders};

    const refused = try harness.get("/posts/shared");
    try std.testing.expectEqual(@as(u16, 403), refused.status.code());
    try std.testing.expect(contains(refused.body, "Ask for a link"));

    const heads = [_][]const u8{
        "GET /posts/shared HTTP/1.1\r\nHost: h\r\nCookie: a=1; share_pass=letmein\r\n\r\n",
        "GET /posts/shared HTTP/1.1\r\nHost: h\r\nX-Share-Pass: letmein\r\n\r\n",
        "GET /_islands/signed-in HTTP/1.1\r\nHost: h\r\nCookie: share_pass=letmein\r\n\r\n",
    };

    for (heads) |head| {
        const passed = try harness.flow.call(head, "");
        try std.testing.expectEqual(@as(u16, 200), passed.status.code());
        try std.testing.expectEqualStrings("private, no-store", passed.header("Cache-Control").?);
    }

    const passed = try harness.flow.call(heads[0], "");
    try std.testing.expect(contains(passed.body, "Shared"));

    const wrong = "GET /posts/shared HTTP/1.1\r\nHost: h\r\nCookie: share_pass=nope\r\n\r\n";
    const denied = try harness.flow.call(wrong, "");
    try std.testing.expectEqual(@as(u16, 403), denied.status.code());
}

test "assets: the stylesheet and the loader from memory, immutable under the fingerprint" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    const sheet = try harness.get("/_app/app.css");
    try std.testing.expectEqual(@as(u16, 200), sheet.status.code());
    try std.testing.expect(styles(sheet.body, harness.app, "bg-canvas"));
    try std.testing.expectEqualStrings("public, max-age=3600", sheet.header("Cache-Control").?);

    const arena = harness.arena_state.allocator();
    const version: []const u8 = &harness.app.version;
    const stamped = try std.fmt.allocPrint(arena, "/_app/islands.js?v={s}", .{version});
    const loader = try harness.get(stamped);
    try std.testing.expectEqual(@as(u16, 200), loader.status.code());
    try std.testing.expect(contains(loader.body, "customElements.define('publr-island'"));
    const immutable = "public, max-age=31536000, immutable";
    try std.testing.expectEqualStrings(immutable, loader.header("Cache-Control").?);

    const runtime = try harness.get("/_app/publr.js");
    try std.testing.expectEqual(@as(u16, 200), runtime.status.code());
    try std.testing.expect(contains(runtime.body, "?v="));

    const missing = try harness.get("/_app/nope.css");
    try std.testing.expectEqual(@as(u16, 404), missing.status.code());
}

const edge_testing = struct {
    fn private_gate(_: *const sdk.delivery.Delivery) sdk.delivery.Error!sdk.delivery.Verdict {
        return .private;
    }
};

test "a CDN keeps built pages and static islands longer, never what a gate made private" {
    var harness: Harness = undefined;
    try harness.init(.{
        .edge_max_age = 86_400,
    });
    defer harness.deinit();

    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();

    harness.app.output = scratch.dir;
    defer harness.app.output = null;

    _ = try harness.publish("Edge");
    _ = try build.build(harness.app, &harness.flow.project);

    const page = try harness.get("/posts/edge");
    try std.testing.expectEqualStrings("file", page.header("X-Publr-Served").?);
    try std.testing.expectEqualStrings("max-age=86400", page.header("CDN-Cache-Control").?);

    // A static island is a built file too.
    const io = std.testing.io;
    var fragments = try scratch.dir.openDir(io, "_islands", .{
        .iterate = true,
    });
    defer fragments.close(io);

    var iterator = fragments.iterate();
    const entry = (try iterator.next(io)).?;
    const key = entry.name[0 .. entry.name.len - ".html".len];
    const arena = harness.arena_state.allocator();
    const island = try harness.get(try std.fmt.allocPrint(arena, "/_islands/{s}", .{key}));
    try std.testing.expectEqualStrings("max-age=86400", island.header("CDN-Cache-Control").?);

    // Rendered per request: nothing for a CDN.
    const visit = try harness.get("/visit");
    try std.testing.expect(visit.header("CDN-Cache-Control") == null);

    // Made private by a gate: kept by nobody, the CDN included.
    harness.flow.project.delivery_gates = &.{edge_testing.private_gate};
    const gated = try harness.get("/posts/edge");
    try std.testing.expectEqualStrings("private, no-store", gated.header("Cache-Control").?);
    try std.testing.expectEqualStrings("no-store", gated.header("CDN-Cache-Control").?);
}

test "behind a CDN: what is kept is tagged by app and path, purged once it is rewritten" {
    var harness: Harness = undefined;
    try harness.init(.{
        .edge_max_age = 86_400,
    });
    defer harness.deinit();

    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();

    harness.app.output = scratch.dir;
    defer harness.app.output = null;

    const slug = try harness.publish("Tagged");
    _ = try build.build(harness.app, &harness.flow.project);
    // The build holds the publish already: what follows is the next publish alone.
    try build.drain(&harness.flow.project);

    const arena = harness.arena_state.allocator();
    const name = harness.app.spec.name;
    const page = try harness.get(try std.fmt.allocPrint(arena, "/posts/{s}", .{slug}));
    const tags = try std.fmt.allocPrint(arena, "{s},{s}:/posts/{s}", .{ name, name, slug });
    // A post's page reads its own record, never its whole type: another post leaves it be.
    const own = try harness.app.index.keys_of(
        arena,
        try std.fmt.allocPrint(arena, "{s}:/posts/{s}", .{ name, slug }),
    );

    for (own) |key| {
        try std.testing.expect(!std.mem.eql(u8, key, "type:post"));
        try std.testing.expect(!std.mem.eql(u8, key, "records"));
    }

    try std.testing.expectEqualStrings(tags, page.header("Cache-Tag").?);

    // A 404 carries the path asked for: a page built there later purges it.
    const missing = try std.fmt.allocPrint(arena, "{s},{s}:/nowhere", .{ name, name });
    const nowhere = try harness.get("/nowhere");
    try std.testing.expectEqualStrings(missing, nowhere.header("Cache-Tag").?);

    const start = try harness.get(edge.published_route);
    const revision = std.json.parseFromSliceLeaky(struct {
        revision: u64,
    }, arena, start.body, .{
        .ignore_unknown_fields = true,
    }) catch unreachable;

    // Nothing is published until the rebuild wrote it.
    _ = try harness.publish("More");

    const since = try std.fmt.allocPrint(arena, "{s}?since={d}", .{
        edge.published_route,
        revision.revision,
    });
    const before = try harness.get(since);
    try std.testing.expect(!contains(before.body, "/posts/more"));

    const later = sdk.context.wall_clock_ms(std.testing.io) + deps.quiet_ms + 1;
    rebuild.flush(&harness.flow.project, later);

    const after = try harness.get(since);
    const more = try std.fmt.allocPrint(arena, "{s}:/posts/more", .{name});
    const listing = try std.fmt.allocPrint(arena, "{s}:/posts\"", .{name});
    const untouched = try std.fmt.allocPrint(arena, "/posts/{s}", .{slug});
    try std.testing.expect(contains(after.body, "\"reset\":false"));
    try std.testing.expect(contains(after.body, more));
    try std.testing.expect(contains(after.body, listing));
    try std.testing.expect(!contains(after.body, untouched));

    // An app loaded from its folder again: the whole app.
    edge.publish_apps(&harness.flow.project);

    const reloaded = try harness.get(since);
    const whole = try std.fmt.allocPrint(arena, "\"{s}\"", .{name});
    try std.testing.expect(contains(reloaded.body, whole));
}

test "build writes the site, serve prefers the files, a publish drops what read the change" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();

    harness.app.output = scratch.dir;
    defer harness.app.output = null;

    _ = try harness.publish("First");

    const project = &harness.flow.project;
    const summary = try build.build(harness.app, project);
    try std.testing.expect(summary.pages >= 6);
    try std.testing.expect(summary.islands >= 2);
    try std.testing.expect(summary.assets >= 4);

    const arena = harness.arena_state.allocator();
    const io = std.testing.io;
    const home = try scratch.dir.readFileAlloc(io, "index.html", arena, .limited(1 << 20));
    try std.testing.expect(contains(home, ">First</a>"));
    try std.testing.expect(build.built_page(harness.app, arena, "/posts/first") != null);
    try std.testing.expect(build.built_page(harness.app, arena, "/visit") == null);
    try std.testing.expect(build.built_404(harness.app, arena) != null);

    const served = try harness.get("/posts/first");
    try std.testing.expectEqualStrings("file", served.header("X-Publr-Served").?);
    try std.testing.expect(served.header("ETag") != null);

    const tag = served.header("ETag").?;
    const revalidate = try harness.flow.head(
        "GET /posts/first HTTP/1.1\r\nHost: h\r\nIf-None-Match: {s}\r\n\r\n",
        .{tag},
    );
    const not_modified = try harness.flow.call(revalidate, "");
    try std.testing.expectEqual(@as(u16, 304), not_modified.status.code());

    // A second post: the queue holds its keys; after the quiet period the flush drops
    // the listing and the home page, and their next visits build them with it.
    _ = try harness.publish("Second");

    const later = sdk.context.wall_clock_ms(std.testing.io) + deps.quiet_ms + 1;
    try std.testing.expect(rebuild.due(project, later));
    rebuild.flush(project, later);
    try std.testing.expect(!rebuild.due(project, later));
    try std.testing.expect(build.built_page(harness.app, arena, "/posts") == null);

    const second = try harness.get("/posts/second");
    try std.testing.expectEqualStrings("on-visit", second.header("X-Publr-Built").?);
    try std.testing.expect(contains(second.body, "<code>second</code>"));

    _ = try harness.get("/posts");

    const listing = build.built_page(harness.app, arena, "/posts").?;
    try std.testing.expect(contains(listing, "Second"));
    try std.testing.expect(contains(listing, "First"));
}

test "refresh: a current build is left alone, a publish rebuilds its pages, another app all" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();

    harness.app.output = scratch.dir;
    defer harness.app.output = null;

    _ = try harness.publish("First");

    const project = &harness.flow.project;
    const io = std.testing.io;

    // No marker: the folder is built whole, and the marker is left behind.
    const first = try rebuild.refresh(project, .every_page);
    try std.testing.expectEqual(rebuild.Outcome.built, first.outcome);
    try std.testing.expect(first.full.pages >= 6);
    try std.testing.expect(markers.marker_matches(harness.app));

    // Nothing changed: nothing is rendered, nothing written.
    const again = try rebuild.refresh(project, .every_page);
    try std.testing.expectEqual(rebuild.Outcome.current, again.outcome);
    try std.testing.expectEqual(@as(u32, 0), again.written);

    // A publish while no server ran: only what read the change is rendered again.
    _ = try harness.publish("Second");

    const after = try rebuild.refresh(project, .every_page);
    try std.testing.expectEqual(rebuild.Outcome.refreshed, after.outcome);
    try std.testing.expect(after.written >= 1);
    try std.testing.expect(after.written < first.full.pages);
    try std.testing.expectEqual(@as(u32, 0), after.removed);

    const arena = harness.arena_state.allocator();
    const second = build.built_page(harness.app, arena, "/posts/second").?;
    try std.testing.expect(contains(second, "<code>second</code>"));
    const settled = try rebuild.refresh(project, .every_page);
    try std.testing.expectEqual(rebuild.Outcome.current, settled.outcome);

    // A folder another app (or address) built is another site: built whole.
    const foreign = "0000000000000000\n";
    try scratch.dir.writeFile(io, .{
        .sub_path = markers.marker_path,
        .data = foreign,
    });
    try std.testing.expect(!markers.marker_matches(harness.app));

    const other = try rebuild.refresh(project, .every_page);
    try std.testing.expectEqual(rebuild.Outcome.built, other.outcome);
    try std.testing.expect(markers.marker_matches(harness.app));
}

test "a path mount answers below its path, with its own islands, assets and 404" {
    var harness: Harness = undefined;
    try harness.init(.{
        .base_url = "http://example.test",
    });
    defer harness.deinit();

    _ = try harness.publish("Counted");

    const docs = try harness.get("/docs");
    try std.testing.expectEqual(@as(u16, 200), docs.status.code());
    try std.testing.expect(contains(docs.body, "The docs"));
    try std.testing.expect(contains(docs.body, "<publr-island src=\"/docs/_islands/count\""));
    try std.testing.expect(contains(docs.body, "href=\"/docs/mark.svg\""));
    try std.testing.expect(contains(docs.body, "src=\"/docs/_app/toolbar.js?v="));

    const guide = try harness.get("/docs/guide");
    try std.testing.expect(contains(guide.body, "The guide"));

    const missing = try harness.get("/docs/nope");
    try std.testing.expectEqual(@as(u16, 404), missing.status.code());
    try std.testing.expect(contains(missing.body, "Not in the docs."));

    const island = try harness.get("/docs/_islands/count");
    try std.testing.expect(contains(island.body, "1 posts on the site"));

    const sheet = try harness.get("/docs/_app/app.css");
    const docs_app = harness.app_named("docs");
    try std.testing.expect(styles(sheet.body, docs_app, "bg-paper"));
    try std.testing.expect(docs_app.book.class_id("bg-canvas") == null);

    // A template from a shared folder, and what it imports, are the importing app's own.
    const docs_text = try harness.decoded(docs_app, docs.body);
    try std.testing.expect(contains(docs_text, "Made with <span class=\"tracking-widest\">Publr"));
    try std.testing.expect(styles(sheet.body, docs_app, "italic"));
    try std.testing.expect(styles(sheet.body, docs_app, "tracking-widest"));

    // A public file is at its own path under the mount; /_app/ is only what Publr generates.
    const mark = try harness.get("/docs/mark.svg");
    try std.testing.expectEqual(@as(u16, 200), mark.status.code());
    const moved = try harness.get("/docs/_app/mark.svg");
    try std.testing.expectEqual(@as(u16, 404), moved.status.code());

    // A path that only starts like the mount is the root app's.
    const near = try harness.get("/docsx");
    try std.testing.expect(contains(near.body, "Nothing lives at this address."));
}

test "a subdomain answers with its own app, whose middleware sees the path inside it" {
    var harness: Harness = undefined;
    try harness.init(.{
        .base_url = "http://example.test:8080",
    });
    defer harness.deinit();

    const head = try harness.flow.head(
        "GET /anything HTTP/1.1\r\nHost: portal.example.test:8080\r\n\r\n",
        .{},
    );
    const portal = try harness.flow.call(head, "");
    const expected = "{\"app\":\"portal\",\"path\":\"/anything\",\"signed_in\":false," ++
        "\"query\":\"\",\"note\":null}";

    try std.testing.expectEqualStrings(expected, portal.body);

    // Middleware reads the query as sent and a posted form's fields, decoded.
    const form = "note=hi+there%21";
    const posted_head = try harness.flow.head(
        "POST /anything?code=a%2Fb&state=s HTTP/1.1\r\nHost: portal.example.test:8080\r\n" ++
            "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: {d}\r\n\r\n",
        .{form.len},
    );
    const posted = try harness.flow.call(posted_head, form);

    try std.testing.expect(contains(posted.body, "\"query\":\"code=a%2Fb&state=s\""));
    try std.testing.expect(contains(posted.body, "\"note\":\"hi there!\""));

    // The same path on the domain is the root app's; an unknown subdomain too.
    const domain = try harness.get("/anything");
    try std.testing.expect(contains(domain.body, "Nothing lives at this address."));

    const other = try harness.flow.head(
        "GET / HTTP/1.1\r\nHost: shop.example.test:8080\r\n\r\n",
        .{},
    );
    const home = try harness.flow.call(other, "");
    try std.testing.expect(contains(home.body, "<title>Publr</title>"));
}

test "an app that names roles sees an account holding none of them as nobody" {
    var harness: Harness = undefined;
    try harness.init(.{
        .base_url = "http://example.test",
    });
    defer harness.deinit();

    const users = @import("../operations/user.zig");
    const sign_in = @import("../operations/sign_in.zig");
    var system = harness.inner.ctx(.system);
    const password = "correct horse battery";

    for ([_][]const u8{ "editor", "admin" }) |name| {
        const arena = harness.arena_state.allocator();
        const email = try std.fmt.allocPrint(arena, "{s}@x.test", .{name});

        _ = try registry.SDK.dispatch(&system, users.Create, .{
            .email = email,
            .display_name = name,
            .roles = &.{name},
            .password = password,
        });
    }

    const cases = [_]struct {
        email: []const u8,
        signed_in: []const u8,
    }{
        .{
            .email = "editor@x.test",
            .signed_in = "true",
        },
        .{
            .email = "admin@x.test",
            .signed_in = "false",
        },
    };

    for (cases) |case| {
        var anonymous = harness.inner.ctx(.anonymous);

        anonymous.now_ms = sdk.context.wall_clock_ms(std.testing.io);

        const session = try registry.SDK.dispatch(&anonymous, sign_in.SignIn, .{
            .email = case.email,
            .password = password,
        });
        const head = try harness.flow.head("GET / HTTP/1.1\r\nHost: portal.example.test\r\n" ++
            "Cookie: publr_session={s}\r\n\r\n", .{session.token});
        const portal = try harness.flow.call(head, "");
        const expected = try std.fmt.allocPrint(
            harness.arena_state.allocator(),
            "\"signed_in\":{s},",
            .{case.signed_in},
        );

        try std.testing.expect(contains(portal.body, expected));
    }
}

test "with an app on a subdomain, one sign-in holds on every app of the domain" {
    var harness: Harness = undefined;
    try harness.init(.{
        .base_url = "https://example.test",
    });
    defer harness.deinit();

    const users = @import("../operations/user.zig");
    var system = harness.inner.ctx(.system);

    _ = try registry.SDK.dispatch(&system, users.Create, .{
        .email = "ed@x.test",
        .display_name = "Ed",
        .roles = &.{"editor"},
        .password = "correct horse battery",
    });

    const signed = try harness.flow.call(
        "POST /api/auth/sign-in HTTP/1.1\r\nHost: example.test\r\n" ++
            "Origin: http://example.test\r\nContent-Type: application/json\r\n" ++
            "Content-Length: 0\r\n\r\n",
        "{\"email\":\"ed@x.test\",\"password\":\"correct horse battery\"}",
    );
    const cookie = signed.header("Set-Cookie").?;

    try std.testing.expect(contains(cookie, "; Domain=example.test"));

    // No domain to share: an address keeps the cookie the host's own.
    harness.flow.project.domain = "127.0.0.1";
    try std.testing.expect(harness.flow.project.cookie_domain() == null);
}

test "a feed is served as XML, built and unbuilt, and the sitemap leaves it out" {
    var harness: Harness = undefined;
    try harness.init(.{
        .base_url = "https://example.test",
    });
    defer harness.deinit();

    _ = try harness.publish("Fish & chips");

    const drawn = try harness.get("/feed.xml");
    try std.testing.expectEqual(@as(u16, 200), drawn.status.code());
    try std.testing.expectEqualStrings("render", drawn.header("X-Publr-Served").?);
    try std.testing.expectEqualStrings(xml_type, drawn.header("Content-Type").?);
    try std.testing.expect(std.mem.startsWith(u8, drawn.body, "<?xml version=\"1.0\""));
    try std.testing.expect(contains(drawn.body, "<title>Fish &amp; chips</title>"));
    const link = "<link>https://example.test/posts/fish-chips</link>";
    try std.testing.expect(contains(drawn.body, link));
    try std.testing.expect(!contains(drawn.body, "<style>"));

    const summary = try build.build_all(&harness.flow.project);
    try std.testing.expectEqual(@as(u32, 0), summary.failed);

    const built = try harness.get("/feed.xml");
    try std.testing.expectEqualStrings("file", built.header("X-Publr-Served").?);
    try std.testing.expectEqualStrings(xml_type, built.header("Content-Type").?);
    try std.testing.expectEqualStrings(drawn.body, built.body);

    const home = try harness.get("/");
    try std.testing.expectEqualStrings("text/html; charset=utf-8", home.header("Content-Type").?);

    const arena = harness.arena_state.allocator();
    const out = harness.scratch.dir;
    const io = std.testing.io;
    // Its own file, as a static host serves it, not a folder's index.html.
    const file = try out.readFileAlloc(io, "www/feed.xml", arena, .limited(1 << 20));
    try std.testing.expectEqualStrings(drawn.body, file);

    const sitemap = try out.readFileAlloc(io, "www/sitemap.xml", arena, .limited(1 << 20));
    try std.testing.expect(contains(sitemap, "<loc>https://example.test/posts/fish-chips</loc>"));
    try std.testing.expect(!contains(sitemap, "feed.xml"));
}

const xml_type = "application/xml; charset=utf-8";

test "every app builds into its own folder, its sitemap at its own address" {
    var harness: Harness = undefined;
    try harness.init(.{
        .base_url = "https://example.test",
    });
    defer harness.deinit();

    _ = try harness.publish("Built");

    const summary = try build.build_all(&harness.flow.project);
    try std.testing.expectEqual(@as(u32, 0), summary.failed);

    const arena = harness.arena_state.allocator();
    const io = std.testing.io;
    const out = harness.scratch.dir;
    const docs = try out.readFileAlloc(io, "docs/index.html", arena, .limited(1 << 20));
    try std.testing.expect(contains(docs, "The docs"));
    _ = try out.readFileAlloc(io, "docs/mark.svg", arena, .limited(1 << 10));
    _ = try out.readFileAlloc(io, "docs/_app/app.css", arena, .limited(1 << 20));
    _ = try out.readFileAlloc(io, "www/posts/built/index.html", arena, .limited(1 << 20));

    const sitemap = try out.readFileAlloc(io, "docs/sitemap.xml", arena, .limited(1 << 20));
    try std.testing.expect(contains(sitemap, "<loc>https://example.test/docs/guide</loc>"));
    const sitemap_served = try harness.get("/docs/sitemap.xml");
    try std.testing.expectEqual(@as(u16, 200), sitemap_served.status.code());
    const listed = "<loc>https://example.test/docs/guide</loc>";
    try std.testing.expect(contains(sitemap_served.body, listed));

    // The app with no pages has no folder.
    try std.testing.expectError(error.FileNotFound, out.openDir(io, "portal", .{}));

    const served = try harness.get("/docs/guide");
    try std.testing.expectEqualStrings("file", served.header("X-Publr-Served").?);
}

test "`_actions` reaches only operations for untrusted callers: anything else is not there" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    const ask = "OPTIONS /_actions/{s} HTTP/1.1\r\nHost: h\r\n" ++
        "Origin: http://elsewhere.example\r\nAccess-Control-Request-Method: POST\r\n\r\n";
    const shut = try harness.flow.call(try harness.flow.head(ask, .{"app.greeter.count"}), "");

    try std.testing.expectEqual(@as(u16, 404), shut.status.code());
    try std.testing.expect(shut.header("Access-Control-Allow-Origin") == null);
}

test "visitors and `_actions`: dynamic answers set the visitor, static ones never; calls checked" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    const island = try harness.get("/_islands/signed-in");
    const cookie = island.header("Set-Cookie") orelse "";
    try std.testing.expect(std.mem.startsWith(u8, cookie, "publr_visitor="));
    try std.testing.expect(contains(cookie, "HttpOnly; SameSite=Lax"));

    const known = try harness.flow.head("GET /_islands/signed-in HTTP/1.1\r\nHost: h\r\n" ++
        "Cookie: publr_visitor=0123456789abcdef01234567\r\n\r\n", .{});
    const kept = try harness.flow.call(known, "");
    try std.testing.expect(kept.header("Set-Cookie") == null);

    const home = try harness.get("/");
    try std.testing.expect(home.header("Set-Cookie") == null);

    const read = try harness.get("/_actions/app.greeter.wave");
    try std.testing.expectEqual(@as(u16, 405), read.status.code());

    const json_head = "POST /_actions/{s} HTTP/1.1\r\nHost: h\r\nOrigin: {s}\r\n" ++
        "Content-Type: application/json\r\nContent-Length: 2\r\nPublr-Request: 1\r\n\r\n";
    const unmarked = "POST /_actions/app.greeter.wave HTTP/1.1\r\nHost: h\r\n" ++
        "Origin: http://h\r\n" ++
        "Content-Type: application/json\r\nContent-Length: 2\r\n\r\n";
    // From another site it is reached the same way, as nobody (`api.zig`'s own tests call
    // one); a name no plugin answers is not found from anywhere.
    const foreign = try harness.flow.call(try harness.flow.head(json_head, .{
        "app.greeter.wave", "http://evil.example",
    }), "{}");
    try std.testing.expectEqual(@as(u16, 404), foreign.status.code());

    const bare = try harness.flow.call(try harness.flow.head(unmarked, .{}), "{}");
    try std.testing.expectEqual(@as(u16, 403), bare.status.code());

    const core = try harness.flow.call(try harness.flow.head(json_head, .{
        "app.record.save", "http://h",
    }), "{}");
    try std.testing.expectEqual(@as(u16, 404), core.status.code());

    const odd = try harness.flow.call(try harness.flow.head(json_head, .{
        "../record/save", "http://h",
    }), "{}");
    try std.testing.expectEqual(@as(u16, 404), odd.status.code());
}

test "an app given an address answers there at its root, and its old path moves there" {
    var harness: Harness = undefined;
    try harness.init(.{
        .base_url = "https://example.test",
        .dev = true,
        .addresses = &.{.{
            .site = "https://example.test",
            .app = "docs",
            .url = "https://docs.example.test",
        }},
    });
    defer harness.deinit();

    const docs = harness.app_named("docs");

    try std.testing.expect(docs.own_host());
    try std.testing.expectEqualStrings("https://docs.example.test", docs.url);
    try std.testing.expectEqualStrings("", docs.base());

    const own_host = "GET {s} HTTP/1.1\r\nHost: docs.example.test\r\n\r\n";
    const index = try harness.flow.call(try harness.flow.head(own_host, .{"/"}), "");

    try std.testing.expectEqual(@as(u16, 200), index.status.code());
    try std.testing.expect(contains(index.body, "href=\"/guide\""));

    const moved = try harness.get("/docs/guide");

    try std.testing.expectEqual(@as(u16, 301), moved.status.code());
    const location = moved.header("Location").?;

    try std.testing.expectEqualStrings("https://docs.example.test/guide", location);

    const home = try harness.get("/");

    try std.testing.expectEqual(@as(u16, 200), home.status.code());
}

test "a static island prerendered inside a prerendered dynamic island builds with both copies" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    const page = try harness.get("/prerendered");
    try std.testing.expectEqual(@as(u16, 200), page.status.code());
    // The dynamic island's copy, drawn for nobody, and the static one inside it.
    try std.testing.expect(contains(page.body, "prerendered>"));
    try std.testing.expect(contains(page.body, "<span>Inner"));
}

test "a [slug] page whose record only members read is drawn for each visitor, never built" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    const slug = try harness.publish("Members only");
    var system = harness.inner.ctx(.system);
    const listed = try registry.SDK.dispatch(&system, record_operations.List, .{
        .type = "post",
        .slug = slug,
        .limit = 1,
    });
    const id = listed.records[0].id;

    // Its own row opens it to members alone; visitors are asked to sign in.
    const given = try registry.SDK.dispatch(&system, access_operations.Give, .{
        .record = id,
        .who = "role:member",
    });
    _ = try build.build(harness.app, &harness.flow.project);

    const arena = harness.arena_state.allocator();
    const path = try std.fmt.allocPrint(arena, "/posts/{s}", .{slug});

    // What stands in its place differs by reader: no file, drawn per request.
    try std.testing.expect(build.built_page(harness.app, arena, path) == null);

    const page = try harness.get(path);
    try std.testing.expectEqualStrings("render", page.header("X-Publr-Served").?);

    // Open to everyone again: the page depends on that record, so its next visit builds it.
    _ = try registry.SDK.dispatch(&system, access_operations.Remove, .{
        .id = given.access.id,
    });
    rebuild.flush(
        &harness.flow.project,
        sdk.context.wall_clock_ms(std.testing.io) + deps.quiet_ms + 1,
    );

    const opened = try harness.get(path);
    try std.testing.expectEqualStrings("on-visit", opened.header("X-Publr-Built").?);
    try std.testing.expect(build.built_page(harness.app, arena, path) != null);
}

test "built on visit: a page closed to visitors is built once access opens it to everyone" {
    var harness: Harness = undefined;
    try harness.init(.{
        .on_demand = true,
    });
    defer harness.deinit();

    const slug = try harness.publish("Opens later");
    var system = harness.inner.ctx(.system);
    const listed = try registry.SDK.dispatch(&system, record_operations.List, .{
        .type = "post",
        .slug = slug,
        .limit = 1,
    });
    const given = try registry.SDK.dispatch(&system, access_operations.Give, .{
        .record = listed.records[0].id,
        .who = "role:member",
    });
    _ = try build.build(harness.app, &harness.flow.project);

    const arena = harness.arena_state.allocator();
    const path = try std.fmt.allocPrint(arena, "/posts/{s}", .{slug});
    const closed = try harness.get(path);

    // Its first visit finds it closed to some readers: drawn for each, and known so.
    try std.testing.expectEqualStrings("render", closed.header("X-Publr-Served").?);
    try std.testing.expect(build.per_reader(harness.app, arena, path));

    const artifact = try std.fmt.allocPrint(arena, "{s}:{s}", .{ harness.app.spec.name, path });
    const record_key = try std.fmt.allocPrint(arena, "record:{s}", .{listed.records[0].id});
    var reads_record = false;

    for (try harness.app.index.keys_of(arena, artifact)) |key| {
        reads_record = reads_record or std.mem.eql(u8, key, record_key);
    }

    try std.testing.expect(reads_record);

    // The page depends on that record: opening it lets the next visit build it.
    _ = try registry.SDK.dispatch(&system, access_operations.Remove, .{
        .id = given.access.id,
    });
    rebuild.flush(
        &harness.flow.project,
        sdk.context.wall_clock_ms(std.testing.io) + deps.quiet_ms + 1,
    );

    try std.testing.expect(!build.per_reader(harness.app, arena, path));

    const opened = try harness.get(path);
    try std.testing.expectEqualStrings("on-visit", opened.header("X-Publr-Built").?);
}

test "built on visit: a new build judges again every page it found drawn per visitor" {
    var harness: Harness = undefined;
    try harness.init(.{
        .on_demand = true,
    });
    defer harness.deinit();

    const slug = try harness.publish("Closed");
    var system = harness.inner.ctx(.system);
    const listed = try registry.SDK.dispatch(&system, record_operations.List, .{
        .type = "post",
        .slug = slug,
        .limit = 1,
    });
    _ = try registry.SDK.dispatch(&system, access_operations.Give, .{
        .record = listed.records[0].id,
        .who = "role:member",
    });
    _ = try build.build(harness.app, &harness.flow.project);

    const arena = harness.arena_state.allocator();
    const path = try std.fmt.allocPrint(arena, "/posts/{s}", .{slug});

    _ = try harness.get(path);
    try std.testing.expect(build.per_reader(harness.app, arena, path));

    // The app built again (its templates changed, the server restarted): the mark goes,
    // and the page's next visit finds out anew.
    _ = try build.build(harness.app, &harness.flow.project);
    try std.testing.expect(!build.per_reader(harness.app, arena, path));
}

test "a build starts from an emptied folder: a page an earlier one left is drawn again" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    const slug = try harness.publish("Kept");
    _ = try build.build(harness.app, &harness.flow.project);

    // Built on its first visit by the templates before (`.isr`, or a `[slug]` page whose
    // records the build does not list): no build writes it, so this one takes it away.
    try harness.app.output.?.createDirPath(std.testing.io, "left");
    try harness.app.output.?.writeFile(std.testing.io, .{
        .sub_path = "left/index.html",
        .data = "<p>the old template</p>",
    });
    _ = try build.build(harness.app, &harness.flow.project);

    const arena = harness.arena_state.allocator();
    const path = try std.fmt.allocPrint(arena, "/posts/{s}", .{slug});

    try std.testing.expect(build.built_page(harness.app, arena, "/left") == null);
    try std.testing.expect(build.built_page(harness.app, arena, path) != null);
}

test "apps load names what loads but is likely not meant: the app, the template and why" {
    // What it refuses or fails is said on the log, as expected here.
    std.testing.log_level = .err;

    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    const arena = harness.arena_state.allocator();
    const app = harness.app;
    const kept = app.program;
    defer app.program = kept;

    const engine = @import("../template.zig");
    var diagnostic: engine.Diagnostic = .{
        .arena = arena,
    };
    const program = try engine.load(std.testing.allocator, &.{.{
        .rel = "content/index.publr",
        .source = "<p>{Math.random() < 2 ? 'yes' : 'no'}</p>",
    }}, &diagnostic, kept.?.options);
    defer {
        program.deinit();
        std.testing.allocator.destroy(program);
    }

    app.program = program;

    const one: []const App = harness.app[0..1];
    const said = try loaded_warnings(arena, one);

    try std.testing.expectEqual(@as(usize, 1), said.len);
    try std.testing.expect(std.mem.startsWith(u8, said[0], "[www] content/index.publr: "));
    try std.testing.expect(std.mem.indexOf(u8, said[0], "random on purpose") != null);
}
