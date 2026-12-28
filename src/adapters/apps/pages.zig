//! Pages: an app's routes matched at request time (a publish that adds a page needs
//! no restart), served from the static build when one exists and rendered otherwise, and
//! the one render the server, the build and the tests all use.

const std = @import("std");
const access_model = @import("../../model/access.zig");
const http = @import("../../lib/http.zig");
const db = @import("../../lib/db.zig");
const delivery = @import("delivery.zig");
const request_hooks = @import("request_hooks.zig");
const middleware = @import("middleware.zig");
const edge = @import("edge.zig");
const engine = @import("../../template.zig");
const apps_adapter = @import("../apps.zig");
const context_module = @import("context.zig");
const sdk = @import("../../sdk.zig");
const report = @import("../../lib/report.zig");
const Memo = @import("context.zig").Memo;
const build = @import("build.zig");
const visitor = @import("visitor.zig");
const public = @import("public.zig");
const block_css = @import("block_css.zig");
const kept_fonts = @import("kept_fonts.zig");
const shell = @import("shell.zig");
const framed = @import("framed.zig");
const ids = @import("../../lib/id.zig");
const Project = @import("../../server/project.zig").Project;
const Target = Project.Target;
const App = @import("state.zig").App;
const Caller = @import("../../sdk.zig").Caller;
const identity_module = @import("../rest/identity.zig");
const registry = @import("../../server/registry.zig");

const Request = http.Request;
const Response = http.Response;
const HttpContext = http.Context;
const Context = context_module.Context;
const model_dimension = @import("../../model/dimension.zig");

pub const Renderer = engine.Renderer(Context);

/// How long a visitor may reuse a page without asking: the same minute a static island is
/// kept. After it the browser asks again (by ETag) before it shows the page, never showing
/// an old copy while it asks, so a change is on every page a minute later at most.
pub const page_max_age: u32 = 60;

/// The renderer for a page or fragment in `place`'s language: its islands are asked for
/// under the language's address, so they read in it too.
pub fn renderer(arena: std.mem.Allocator, app: *const App, place: model_dimension.Place) Renderer {
    std.debug.assert(app.pages().templates.len > 0);
    std.debug.assert(app.pages().options.pjsx.len == app.spec.pjsx_renders.len);

    const base = if (place.address.len == 0)
        app.base()
    else
        std.mem.concat(arena, u8, &.{ app.base(), place.address }) catch app.base();

    return .{
        .templates = app.pages().templates,
        .pjsx = app.spec.pjsx_renders,
        .arena = arena,
        .engine = app.pages().engine,
        .base = base,
    };
}

/// One page of the app into `arena`, as its design has it: the published overrides of
/// its template and template parts applied (`design.zig`).
pub fn render_page(
    arena: std.mem.Allocator,
    app: *const App,
    index: u32,
    context: Context,
) ![]const u8 {
    std.debug.assert(index < app.pages().templates.len);
    std.debug.assert(context.app == app);

    const html = try render_file_page(arena, app, index, context);
    const rel = app.pages().templates[index].rel;
    const designed = try @import("design.zig").apply(context, rel, html);

    const styled = try block_css.apply(arena, app, designed);

    return kept_fonts.apply(arena, context, styled);
}

/// One page of the app into `arena`, as its files have it.
pub fn render_file_page(
    arena: std.mem.Allocator,
    app: *const App,
    index: u32,
    context: Context,
) ![]const u8 {
    std.debug.assert(index < app.pages().templates.len);
    std.debug.assert(context.app == app);

    if (context.request == null) {
        if (app.options.diagnostic) |reason| reason.len = 0;
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    var memo: Memo = .{};
    var page_context = context;

    page_context.page = &app.pages().templates[index];
    page_context.memo = &memo;
    try renderer(arena, app, context.place).render(&out.writer, index, &page_context, .{});

    return out.written();
}

/// A `[slug]` page of the app as its files have it, showing `shown` where it reads its
/// entry: a record not published yet, or a new one's stand-in (`stand_in`).
pub fn render_shown(
    arena: std.mem.Allocator,
    app: *const App,
    index: u32,
    context: Context,
    shown: Context.Entry,
) ![]const u8 {
    std.debug.assert(shown.type.len > 0);
    std.debug.assert(shown.data.document == .object);

    var shown_context = context;

    shown_context.params = .{
        .slug = shown.slug orelse "",
    };
    shown_context.shown = shown;

    const html = try render_file_page(arena, app, index, shown_context);

    return block_css.apply(arena, app, html);
}

/// A new record of the type as its page reads it: no id, slug or title, `document` its
/// fields (the type's defaults), an empty one when null.
pub fn stand_in(
    arena: std.mem.Allocator,
    handle: []const u8,
    document: ?std.json.Value,
) !Context.Entry {
    std.debug.assert(handle.len > 0);
    std.debug.assert(document == null or document.? == .object);

    const fields = document orelse std.json.Value{
        .object = .empty,
    };

    return .{
        .id = "",
        .type = handle,
        .slug = null,
        .title = "",
        .created_at = "",
        .updated_at = "",
        .data = .{
            .arena = arena,
            .document = fields,
        },
    };
}

/// A component wrapped as the fragment the loader patches in.
pub fn render_fragment(
    arena: std.mem.Allocator,
    app: *const App,
    island: *const engine.Island,
    context: Context,
) ![]const u8 {
    std.debug.assert(island.template < app.pages().templates.len);
    std.debug.assert(context.page == null);

    if (context.request == null) {
        if (app.options.diagnostic) |reason| reason.len = 0;
    }

    var body: std.Io.Writer.Allocating = .init(arena);
    var out: std.Io.Writer.Allocating = .init(arena);
    var memo: Memo = .{};
    var fragment_context = context;

    fragment_context.memo = &memo;
    const fragment_renderer = renderer(arena, app, context.place);

    try fragment_renderer.render(&body.writer, island.template, &fragment_context, .{
        .values = island.props,
    });
    try out.writer.print("<template patchfor=\"{s}\"", .{island.key});

    // A dynamic island tells what it read, and as of which change: a `live` one, or one
    // waiting for a job's answer, is watched over `/_live` and drawn again the moment any
    // of it changes; a write from the page (`Publr.call`) redraws those that read what it
    // changed.
    if (context.watched) |watched| {
        try out.writer.print(" data-revision=\"{d}\" data-reads=\"", .{watched.revision});

        for (watched.deps.keys.items, 0..) |key, index| {
            const separator: []const u8 = if (index == 0) "" else " ";

            try out.writer.print("{s}{f}", .{ separator, html_escaped(key) });
        }

        try out.writer.writeAll("\"");

        if (watched.waiting) {
            try out.writer.writeAll(" data-waiting");
        }
    }

    try out.writer.print(">{s}</template>\n", .{body.written()});

    return out.written();
}

fn html_escaped(text: []const u8) std.fmt.Alt([]const u8, write_escaped) {
    return .{
        .data = text,
    };
}

fn write_escaped(text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    std.debug.assert(text.len <= 64 << 10);

    for (text) |char| {
        switch (char) {
            '"' => try writer.writeAll("&quot;"),
            '&' => try writer.writeAll("&amp;"),
            '<' => try writer.writeAll("&lt;"),
            else => try writer.writeByte(char),
        }
    }
}

/// A request for one of the app's pages: its middleware, then its routes, then its 404.
pub fn dispatch(
    project: *const Project,
    target: Target,
    request: *Request,
    response: *Response,
    ctx: *HttpContext,
) anyerror!void {
    std.debug.assert(ctx.user_data != null);
    std.debug.assert(target.path.len > 0);

    switch (try shell.answer(project, target.app, ctx.arena, request, response)) {
        .plain => return serve(project, target, request, response, ctx),
        .sandboxed => {
            // The page as the frame's visitor gets it, never as the administrator.
            var buffer: [ids.len]u8 = undefined;
            const visitor_id = framed.visitor_of(project, request, &buffer);
            var as_visitor = try framed.as_visitor(project, ctx.arena, request, visitor_id);

            try serve(project, target, &as_visitor, response, ctx);
            try shell.guard(target.app, visitor_id, response);
            try shell.seal(response);
        },
    }
}

fn serve(
    project: *const Project,
    target: Target,
    request: *Request,
    response: *Response,
    ctx: *HttpContext,
) anyerror!void {
    std.debug.assert(ctx.user_data != null);
    std.debug.assert(target.path.len > 0);

    const app = target.app;

    if (try middleware.answer(project, app, target.path, ctx.arena, request, response)) {
        return;
    }

    if (!app.build_ready) {
        return unavailable(response, not_built);
    }

    if (request.method() != .get and request.method() != .head) {
        try apps_adapter.serve_as(response, app, .memory);

        return response.text(.not_found, "Not Found");
    }

    const matched = if (app.program) |program| program.match(target.path) else null;
    const fixed_page = if (matched) |found| found.slug == null else false;

    // A page at a fixed path wins; anywhere else a public file comes before a `[slug]`
    // page and the 404, and, like every asset, is never gated.
    if (!fixed_page and try public.serve(app, target.path, request, response, ctx)) {
        return;
    }

    const door = try delivery.door(project, ctx.arena, request, response);

    if (door == .refused) {
        return;
    }

    if (app.program == null) {
        try apps_adapter.serve_as(response, app, .memory);

        return response.text(.not_found, "Not Found");
    }

    var hooked = target;

    if (try request_hooks.run(project, &hooked, request, response, ctx.arena)) {
        return;
    }

    if (matched) |found| {
        try render(project, hooked, found, .ok, request, response, ctx);
    } else {
        try not_found(project, hooked, request, response, ctx);
    }

    // A page read in what a hook chose is this visitor's own.
    if (door == .private or hooked.place.chosen.len > 0) {
        try delivery.keep_private(response);
    }
}

/// A live page view counted once against the visitor's general limit: the reads the page
/// makes while it is drawn are not counted one by one.
fn view_allowed(
    project: *const Project,
    request: *Request,
    arena: std.mem.Allocator,
    caller: Caller,
    visitor_id: []const u8,
) bool {
    var sdk_ctx = identity_module.request_context(project, request, arena, caller);
    sdk_ctx.visitor = visitor_id;

    registry.SDK.check_limits(&sdk_ctx, "page.view", null) catch |err| switch (err) {
        error.Throttled => return false,
        else => return true,
    };

    return true;
}

/// What a page of an app that did not build answers: visitors learn nothing of the cause, and
/// whoever owns the site learns where it is said.
const not_built = "This page did not build. If the site is yours, run `publr apps load` to " ++
    "see why.";

pub fn unavailable(response: *Response, reason: []const u8) !void {
    std.debug.assert(response.body.len == 0);
    try response.set_header("Cache-Control", "no-store");
    try response.set_header("Retry-After", "60");

    if (reason.len > 0) {
        return response.text(.service_unavailable, reason);
    }

    return response.text(
        .service_unavailable,
        "This site is temporarily unavailable. Please try again later.",
    );
}

/// The built file when the build produced one, else rendered now: a live page, dev,
/// anything not yet built. A `[slug]` page whose entry does not exist is the 404 page.
fn render(
    project: *const Project,
    target: Target,
    matched: engine.Match,
    status: http.Status,
    request: *Request,
    response: *Response,
    ctx: *HttpContext,
) !void {
    std.debug.assert(matched.route.template < target.app.pages().templates.len);
    std.debug.assert(ctx.user_data != null);

    const app = target.app;
    const route = matched.route;

    const full_path = try model_dimension.under(ctx.arena, target.place.address, target.path);

    // A value a request hook chose is read live: the built page is the main one's.
    const buildable = !route.live and target.place.chosen.len == 0;

    if (buildable) {
        if (build.built_page(app, ctx.arena, full_path)) |html| {
            return serve_built(app, route, request, response, ctx, status, full_path, html);
        }
    }

    // Not built yet (`.isr`, served on demand, or dropped after a change): built now, on its
    // first visit, as the build builds it, and served as the file. A page that reads what is
    // open to some readers only, or that fails, is drawn live below; so is any while the site
    // is held and keeps nothing.
    const first_visit = buildable and app.output != null and route.kind != .catch_all and
        !db.held(project.connection) and !build.per_reader(app, ctx.arena, full_path);

    if (first_visit) {
        const params: context_module.Params = .{
            .slug = matched.slug,
        };
        // Its build is now: `Date.now()` in it reads this visit's time.
        app.built_at = sdk.context.wall_clock_ms(project.io);

        const place = target.place;
        const rendered = build.render_url(app, project, route, full_path, params, place, .always);

        if (rendered) |made| {
            if (made.wrote) {
                if (build.built_page(app, ctx.arena, full_path)) |html| {
                    try response.set_header("X-Publr-Built", "on-visit");

                    return serve_built(app, route, request, response, ctx, status, full_path, html);
                }
            }

            // Said once, the moment it is found: its reads stay recorded, so later visits
            // draw it for each visitor without building it again.
            if (made.per_reader) {
                report.info("publr: {s}:{s} is drawn for each visitor, not built: it " ++
                    "reads content open to some readers only. Keep it built: put the " ++
                    "reader's part in a dynamic island (<Part dynamic />)\n", .{
                    app.spec.name,
                    full_path,
                });
            }
        } else |err| {
            if (err != error.EntryNotFound) {
                std.log.warn("page {s}: not built on its visit: {t}", .{ full_path, err });
            }
        }
    }

    const caller: Caller = if (route.live)
        try Context.caller_of(project, app, ctx.arena, request)
    else
        .anonymous;
    const visitor_id = if (route.live)
        try visitor.ensure(project, request, response, ctx.arena)
    else
        "";

    if (route.live and !view_allowed(project, request, ctx.arena, caller, visitor_id)) {
        const words = "Too many requests. Please try again in a minute.";

        try response.set_header("Cache-Control", "no-store");
        try response.set_header("Retry-After", "60");

        return response.text(.too_many_requests, words);
    }

    var redirect_to: ?[]const u8 = null;
    var recorded: context_module.Deps = .{
        .arena = ctx.arena,
        .app = app.spec.name,
    };
    const page_context: Context = .{
        .arena = ctx.arena,
        .project = project,
        .app = app,
        .request = request,
        .params = .{
            .slug = matched.slug,
        },
        .live = route.live,
        .caller = caller,
        .visitor_id = visitor_id,
        .place = target.place,
        .route = route,
        .redirect_to = if (route.live) &redirect_to else null,
        .deps = if (route.live) null else &recorded,
    };
    const drawn = render_page(ctx.arena, app, route.template, page_context);
    const by_reader = recorded.seen.contains(access_model.reader_key);

    // What a page not built reads may be open to some readers and not others: drawn again
    // as this visitor, and kept out of every shared cache.
    if (by_reader) {
        try keep_to_reader(response);

        const reader = try Context.caller_of(project, app, ctx.arena, request);

        if (reader != .anonymous) {
            var as_reader = page_context;

            as_reader.caller = reader;
            as_reader.live = true;
            as_reader.deps = null;
            as_reader.redirect_to = null;

            const html = render_page(ctx.arena, app, route.template, as_reader) catch |err| {
                if (err == error.EntryNotFound) {
                    return not_found(project, target, request, response, ctx);
                }

                return err;
            };

            const content_type = engine.page_types.of_pattern(route.pattern);
            const marked = try dev_marked(app, ctx.arena, content_type, html);

            try response.set_body(status, content_type, marked);

            return;
        }
    }

    const html = drawn catch |err| {
        if (err == error.EntryNotFound) {
            return not_found(project, target, request, response, ctx);
        }

        if (err == error.Redirect) {
            const path = redirect_to orelse return err;

            try apps_adapter.serve_as(response, app, .render);
            return response.redirect(.see_other, path);
        }

        // The visitor gets a plain 500; whoever runs the site reads which page and why.
        const said = if (app.options.diagnostic) |reason| reason.text() else "";
        const separator = if (said.len > 0) ": " else "";
        const rel = app.pages().templates[route.template].rel;

        std.log.warn("page {s}: {t}{s}{s}", .{ rel, err, separator, said });

        return err;
    };

    if (!by_reader) {
        try apps_adapter.serve_as(response, app, .render);
    }

    const content_type = engine.page_types.of_pattern(route.pattern);
    const shown = if (by_reader) try dev_marked(app, ctx.arena, content_type, html) else html;

    try response.set_body(status, content_type, shown);
}

/// Under `--dev`, a page drawn for each visitor because it reads gated content says so on
/// itself, beside the islands' outlines: what it costs and how to keep it built.
fn dev_marked(
    app: *const App,
    arena: std.mem.Allocator,
    content_type: []const u8,
    html: []const u8,
) ![]const u8 {
    std.debug.assert(html.len > 0);
    std.debug.assert(app.css.len > 0);

    // Only a page a browser draws can carry the mark.
    if (!app.options.dev or !engine.page_types.is_html(content_type)) {
        return html;
    }

    const at = std.mem.lastIndexOf(u8, html, "</body>") orelse html.len;

    return std.mem.concat(arena, u8, &.{ html[0..at], per_visitor_mark, html[at..] });
}

const per_visitor_mark = "<div data-publr-dev=\"per-visitor\" style=\"position:fixed;" ++
    "left:12px;bottom:12px;z-index:2147483647;max-width:360px;padding:10px 12px;" ++
    "border:2px dashed rebeccapurple;border-radius:8px;background:#fff;color:#222;" ++
    "font:13px/1.4 system-ui,sans-serif;box-shadow:0 4px 16px rgba(0,0,0,.15)\">" ++
    "<strong>Drawn for each visitor, not built.</strong> This page reads content open to " ++
    "some readers only, so every request draws it. Keep it built: put the reader's part " ++
    "in a dynamic island (<code>&lt;Part dynamic /&gt;</code>).</div>";

/// A built page answered as its file: kept a minute and stale for a day, unless the app's
/// middleware may answer each visitor differently (sign in first, onboarding done).
fn serve_built(
    app: *App,
    route: *const engine.Route,
    request: *Request,
    response: *Response,
    ctx: *HttpContext,
    status: http.Status,
    full_path: []const u8,
    html: []const u8,
) !void {
    std.debug.assert(full_path.len > 0);
    std.debug.assert(html.len > 0);

    const cache: apps_adapter.Cache = if (app.middleware != null) .{} else .{
        .max_age = page_max_age,
    };

    try edge.tag(response, app, ctx.arena, full_path);

    const content_type = engine.page_types.of_pattern(route.pattern);

    return apps_adapter.serve_file(request, response, app, status, content_type, html, cache);
}

/// A page whose reads depend on who reads it: this visitor's alone, never kept by a cache
/// shared with anyone else.
fn keep_to_reader(response: *Response) !void {
    std.debug.assert(response.body.len == 0);
    std.debug.assert(access_model.reader_key.len > 0);

    try response.set_header("X-Publr-Served", "render");
    try response.set_header("Cache-Control", "private, no-store");
    try response.set_header("Vary", "Cookie");
}

/// The app's 404 page for a path it has no page for: built when the build wrote it, else
/// rendered; the plain one when the app has none.
pub fn not_found(
    project: *const Project,
    target: Target,
    request: *Request,
    response: *Response,
    ctx: *HttpContext,
) anyerror!void {
    std.debug.assert(ctx.user_data != null);
    std.debug.assert(target.path.len > 0);

    const app = target.app;

    if (!app.build_ready) {
        return unavailable(response, not_built);
    }

    const path = target.path;
    const basename = path[(std.mem.lastIndexOfScalar(u8, path, '/') orelse 0) + 1 ..];

    // Tagged with the path asked for: a page built there later purges the kept 404.
    try edge.tag(response, app, ctx.arena, try model_dimension.under(
        ctx.arena,
        target.place.address,
        path,
    ));

    // A path with an extension is something a browser asked for on its own (favicon.ico,
    // a .map): the plain 404, not the page.
    if (std.mem.indexOfScalar(u8, basename, '.') != null or app.program == null) {
        try apps_adapter.serve_as(response, app, .memory);

        return response.text(.not_found, "Not Found");
    }

    if (build.built_404(app, ctx.arena)) |html| {
        const cache: apps_adapter.Cache = .{
            .max_age = page_max_age,
        };

        const kind = engine.page_types.html;

        return apps_adapter.serve_file(request, response, app, .not_found, kind, html, cache);
    }

    try apps_adapter.serve_as(response, app, .render);

    const index = app.pages().error_404 orelse return response.text(.not_found, "Not Found");
    const html = try render_page(ctx.arena, app, index, .{
        .arena = ctx.arena,
        .project = project,
        .app = app,
        .request = request,
        .place = target.place,
    });

    try response.set_body(.not_found, "text/html; charset=utf-8", html);
}

test "render_shown: a [slug] page with nothing published draws a draft or a stand-in" {
    var harness: apps_adapter.Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    const arena = harness.arena_state.allocator();
    const app = harness.app;
    const index = app.program.?.match("/posts/any").?.route.template;
    const context: Context = .{
        .arena = arena,
        .project = &harness.flow.project,
        .app = app,
    };
    var unpublished = context;
    unpublished.params = .{
        .slug = "any",
    };
    const missing = render_file_page(arena, app, index, unpublished);
    try std.testing.expectError(error.EntryNotFound, missing);

    const blank = try render_shown(arena, app, index, context, try stand_in(arena, "post", null));
    try std.testing.expect(std.mem.indexOf(u8, blank, "href=\"/posts\"") != null);
    const blank_text = try harness.decoded(app, blank);
    try std.testing.expect(std.mem.indexOf(u8, blank_text, "sm:text-5xl\"></h1>") != null);

    // A record's title and slug are fields of its document, as a query answers them.
    const draft_fields = "{\"title\":\"A draft\",\"slug\":\"my-draft\"}";
    const document = try std.json.parseFromSliceLeaky(std.json.Value, arena, draft_fields, .{});
    var draft = try stand_in(arena, "post", document);
    draft.slug = "my-draft";
    draft.title = "A draft";
    const drawn = try render_shown(arena, app, index, context, draft);
    const drawn_text = try harness.decoded(app, drawn);
    try std.testing.expect(std.mem.indexOf(u8, drawn_text, "sm:text-5xl\">A draft</h1>") != null);
    try std.testing.expect(std.mem.indexOf(u8, drawn, "<code>my-draft</code>") != null);

    const other = render_shown(arena, app, index, context, try stand_in(arena, "note", null));
    try std.testing.expectError(error.EntryNotFound, other);
}
