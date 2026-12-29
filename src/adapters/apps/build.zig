//! The static build: every non-live route of an app to `<url>/index.html`, every static
//! island to `_islands/<key>.html`, the assets, a sitemap and the build marker under the
//! app's output folder, `<output>/<app>/`. The surgical rebuild that follows a change is
//! `rebuild.zig`.

const std = @import("std");
const route_records = @import("route_records.zig");
const access_model = @import("../../model/access.zig");
const site_dimensions = @import("../../operations/dimensions.zig");
const report = @import("../../lib/report.zig");
const sdk = @import("../../sdk.zig");
const registry = @import("../../server/registry.zig");
const identity_module = @import("../rest/identity.zig");
const record_operations = @import("../../operations/record.zig");
const term_operations = @import("../../operations/term.zig");
const deps = @import("../../lib/deps.zig");
const engine = @import("../../template.zig");
const context_module = @import("context.zig");
const languages = @import("languages.zig");
const model_dimension = @import("../../model/dimension.zig");
const model_app = @import("../../model/app.zig");
const Place = model_dimension.Place;
const pages = @import("pages.zig");
const markers = @import("markers.zig");
const public = @import("public.zig");
const artifacts = @import("artifacts.zig");
const Project = @import("../../server/project.zig").Project;
const App = @import("state.zig").App;

const Context = context_module.Context;
const Deps = context_module.Deps;
const islands_prefix = context_module.islands_prefix;

pub const entries_per_route_max: u32 = 10_000;
pub const built_page = artifacts.built_page;
pub const built_island = artifacts.built_island;
pub const built_404 = artifacts.built_404;

pub const Summary = struct {
    pages: u32 = 0,
    islands: u32 = 0,
    assets: u32 = 0,
    bytes: u64 = 0,
    /// Apps whose build failed: they answer 503 until a later build succeeds.
    failed: u32 = 0,
};

pub const Write = enum { always, when_changed };
/// Whether a build writes the app's pages now, or leaves each to its first visit (`serve`
/// after a change that reaches every page, such as a plugin turned on or off).
pub const Pages = enum { ahead, on_visit };
pub const Rendered = struct {
    bytes: u64,
    wrote: bool,
    /// It read content open to some readers only: drawn for each visitor, never written.
    per_reader: bool = false,
};

/// Every app as files. Batches pending in the index are moot afterwards and drained.
pub fn build_all(project: *const Project) !Summary {
    std.debug.assert(project.connection.transaction_depth == 0);
    std.debug.assert(project.apps.len > 0);

    var total: Summary = .{};

    for (project.apps) |*app| {
        const summary = build_or_fail(app, project);

        total.pages += summary.pages;
        total.islands += summary.islands;
        total.assets += summary.assets;
        total.bytes += summary.bytes;
        total.failed += summary.failed;
    }

    try drain(project);

    return total;
}

/// One app built, or marked unavailable when it cannot be: the other apps and the admin
/// stay up, and a later write retries it.
pub fn build_or_fail(app: *App, project: *const Project) Summary {
    return build_or_fail_pages(app, project, .ahead);
}

/// `build_or_fail`, its pages written now or left to their first visits.
pub fn build_or_fail_pages(app: *App, project: *const Project, page_build: Pages) Summary {
    std.debug.assert(project.connection.transaction_depth == 0);
    std.debug.assert(app.css.len > 0);

    const summary = build_pages(app, project, page_build) catch |err| {
        fail(app, err);

        return .{
            .failed = 1,
        };
    };

    app.build_ready = true;

    return summary;
}

/// The app's pages answer 503 until a build after the next write succeeds.
pub fn fail(app: *App, err: anyerror) void {
    std.debug.assert(app.spec.name.len > 0);
    std.debug.assert(@errorName(err).len > 0);

    app.build_ready = false;
    app.retry_revision = app.index.revision() catch 0;

    const cause = if (app.options.diagnostic) |reason| reason.text() else "";

    report.warn_reason(cause, "publr: app {s} did not build: {s}; its pages answer 503, " ++
        "the admin and the other apps stay up", .{ app.spec.name, @errorName(err) });
}

/// One app as files; the marker written last says what built the folder. An app without
/// pages has nothing to build.
pub fn build(app: *App, project: *const Project) !Summary {
    return build_pages(app, project, .ahead);
}

/// `build`, its pages written now or, `on_visit`, left to their first visits (and its static
/// islands to their first fetches) or to the builder beside the server: the folder is
/// emptied and its 404, assets, public files and sitemap written as ever.
pub fn build_pages(app: *App, project: *const Project, page_build: Pages) !Summary {
    std.debug.assert(project.connection.transaction_depth == 0);
    std.debug.assert(app.css.len > 0);

    const program = app.program orelse return .{};

    if (app.output == null) {
        try app.open_output();
    }

    // What an earlier build left goes first: a page built on its first visit (`.isr`, a
    // `[slug]` page whose records the build does not list, everything under `--dev`) was
    // drawn by templates this build may have changed, and is drawn again on its next visit.
    // Every page found drawn per visitor is judged again then too.
    try app.clear_output();
    try forget_per_reader(app);

    var summary: Summary = .{};

    app.built_at = sdk.context.wall_clock_ms(project.io);

    var places_arena = std.heap.ArenaAllocator.init(app.gpa);
    defer places_arena.deinit();

    // Every language its own pages, under its address; a site without languages has one.
    const listed = try languages.places(project, places_arena.allocator());
    const all: []const Place = if (listed.len == 0) &.{.{}} else listed;

    for (all) |place| {
        for (program.routes) |*route| {
            // Drawn per request, or built on its first visit (`.isr`, the whole app on
            // demand, or every page after a change that reached them all): none built now.
            if (route.live or route.isr or app.options.on_demand or page_build == .on_visit) {
                continue;
            }

            try build_route(app, project, route, place, &summary);
        }
    }

    if (program.error_404) |index| {
        if (render_404(app, project, index)) |bytes| {
            summary.bytes += bytes;
            summary.pages += 1;
        } else |err| {
            try leave_undrawn(app, "/404", index, err);
        }
    }

    for (program.islands) |*island| {
        // Left, as the pages are, to their first fetch after a change (`islands.zig`): the
        // server's loop draws none while it swaps new apps in.
        const later = app.options.on_demand or page_build == .on_visit;

        if (!island.dynamic and !later) {
            if (render_island(app, project, island, .always)) |rendered| {
                summary.bytes += rendered.bytes;
                summary.islands += 1;
            } else |err| {
                try leave_island_undrawn(app, island, err);
            }
        }
    }

    const copied = try public.sync(app);

    summary.assets += copied.files;
    summary.bytes += copied.bytes;
    try write_assets(app, &summary);
    try write_sitemap(app, project);
    try markers.write_marker(app);

    if (page_build == .on_visit) {
        markers.mark_dropped(app);
    }

    return summary;
}

fn build_route(
    app: *App,
    project: *const Project,
    route: *const engine.Route,
    place: Place,
    summary: *Summary,
) !void {
    std.debug.assert(!route.live);
    std.debug.assert(route.pattern.len > 0);

    var arena_state = std.heap.ArenaAllocator.init(app.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    switch (route.kind) {
        .static => {
            const url = try model_dimension.under(arena, place.address, route.pattern);
            const rendered = render_url(app, project, route, url, .{}, place, .always) catch |err|
                return leave_undrawn(app, url, route.template, err);

            summary.bytes += rendered.bytes;
            summary.pages += 1;
            report_progress(url, 1, 1);
        },
        .dynamic => {
            const slugs = try slugs_of(app, project, arena, route, place);

            for (slugs, 1..) |shown, done| {
                const slug = shown.slug;
                const in_app = try engine.substitute(arena, route.pattern, slug);
                const url = try model_dimension.under(arena, place.address, in_app);
                const params: context_module.Params = .{
                    .slug = slug,
                };

                report_progress(url, @intCast(done), @intCast(slugs.len));

                const drawn = render_url(app, project, route, url, params, place, .always);
                const rendered = drawn catch |err| {
                    try leave_undrawn(app, url, route.template, err);
                    continue;
                };

                summary.bytes += rendered.bytes;
                summary.pages += 1;
            }

            if (slugs.len > 0) {
                report.info("\n", .{});
            }
        },
        .catch_all => {},
    }
}

/// A page or an island that could not be drawn kept in `Options.undrawn`, the build going on;
/// without it, or out of memory, the build ends with `err`.
pub fn leave_undrawn(app: *const App, place: []const u8, template: u32, err: anyerror) !void {
    std.debug.assert(template < app.pages().templates.len);

    return leave_undrawn_at(app, place, place, template, err);
}

/// A live island that could not be drawn: named by its template, asked for by its key.
pub fn leave_island_undrawn(app: *const App, island: *const engine.Island, err: anyerror) !void {
    std.debug.assert(island.key.len > 0);
    std.debug.assert(island.template < app.pages().templates.len);

    var buffer: [256]u8 = undefined;
    // Dropped error: a key too long to ask for is asked for nowhere.
    const path = std.fmt.bufPrint(&buffer, "{s}{s}", .{ islands_prefix, island.key }) catch "";

    return leave_undrawn_at(app, "", path, island.template, err);
}

/// `path`: where in the app a visitor asks for it; empty for nowhere.
fn leave_undrawn_at(
    app: *const App,
    place: []const u8,
    path: []const u8,
    template: u32,
    err: anyerror,
) !void {
    std.debug.assert(template < app.pages().templates.len);

    const undrawn = app.options.undrawn orelse return err;

    if (err == error.OutOfMemory) {
        return err;
    }

    const said = if (app.options.diagnostic) |reason| reason.text() else "";
    const rel = app.pages().templates[template].rel;
    // Under a subdomain it is asked for by a host name of its own, which a copy served here
    // has not.
    const under_path = app.spec.mount == .path and path.len > 0 and path[0] == '/';
    const base = model_app.base_path(app.spec.mount);
    var buffer: [1024]u8 = undefined;
    // Dropped error: an address too long to ask for is asked for nowhere.
    const joined = std.fmt.bufPrint(&buffer, "{s}{s}", .{ base, path }) catch "";
    const visit = if (under_path) joined else "";

    try undrawn.add(.{
        .app = app.spec.name,
        .place = if (place.len > 0) place else rel,
        .template = rel,
        .why = if (said.len > 0) said else @errorName(err),
        .visit = visit,
    });

    // What was said belongs to this one: the next to fail without a word of its own must not
    // carry it.
    if (app.options.diagnostic) |reason| {
        reason.len = 0;
    }
}

/// What the build is on: the page about to render, one line per route rewritten as it
/// goes (a site of hundreds of pages would otherwise sit silent for minutes). The line
/// is cleared to its end so a shorter URL leaves no tail of the longer one before it.
fn report_progress(url: []const u8, done: u32, total: u32) void {
    std.debug.assert(url.len > 0);
    std.debug.assert(done <= total);

    report.info("\rpublr: building {s} ({d}/{d})\x1b[K", .{ url, done, total });

    if (total == 1) {
        report.info("\n", .{});
    }
}

/// A record (or term) a `[slug]` route has a page for: its slug, and what the page shows.
pub const Shown = struct {
    slug: []const u8,
    id: []const u8,
    title: []const u8,
    type: []const u8,
};

/// The records a `[slug]` route has pages for: the live records of the type its template
/// reads with `getEntry()` (or a taxonomy's live terms, when it names one), those its `where`
/// keeps; none when it reads no entry.
pub fn slugs_of(
    app: *const App,
    project: *const Project,
    arena: std.mem.Allocator,
    route: *const engine.Route,
    place: Place,
) ![]const Shown {
    std.debug.assert(route.kind == .dynamic);
    std.debug.assert(route.template < app.pages().templates.len);

    const template = app.pages().templates[route.template];
    const type_id = entry_type_of(&template) orelse return &.{};
    var sdk_ctx = identity_module.context(project, arena, .anonymous);
    var slugs: std.ArrayList(Shown) = .empty;
    var offset: u32 = 0;

    while (offset < entries_per_route_max) : (offset += record_operations.list_max) {
        const listed = registry.SDK.dispatch(&sdk_ctx, record_operations.List, .{
            .type = type_id,
            .order = .created_desc,
            .limit = record_operations.list_max,
            .offset = offset,
            .dimensions = if (place.code.len > 0)
                site_dimensions.asked_in(&sdk_ctx, place.code)
            else
                .{},
        }) catch |err| switch (err) {
            error.NotFound => return term_slugs(&sdk_ctx, project, arena, &template, place),
            else => return err,
        };

        const shown = try kept_of(project, arena, &template, place, listed.records);

        for (listed.records) |record| {
            if (!route_records.holds(shown, record.id)) {
                continue;
            }

            try slugs.append(arena, .{
                .slug = record.slug orelse continue,
                .id = record.id,
                .title = record.title,
                .type = record.type,
            });
        }

        if (listed.records.len < record_operations.list_max) {
            break;
        }
    }

    return slugs.items;
}

/// The ids of `listed` the route's condition keeps in the language of `place`.
fn kept_of(
    project: *const Project,
    arena: std.mem.Allocator,
    template: *const engine.Template,
    place: Place,
    listed: []const record_operations.Record,
) ![]const []const u8 {
    std.debug.assert(listed.len <= record_operations.list_max);
    std.debug.assert(template.compiled);

    const ids = try arena.alloc([]const u8, listed.len);

    for (listed, ids) |record, *id| {
        id.* = record.id;
    }

    return route_records.kept(project, arena, template, place.code, ids);
}

/// The slugs of a taxonomy's live terms, for a `[slug]` route whose template reads one of
/// its terms; none when there is no such taxonomy a visitor reads.
fn term_slugs(
    sdk_ctx: *sdk.Ctx,
    project: *const Project,
    arena: std.mem.Allocator,
    template: *const engine.Template,
    place: Place,
) ![]const Shown {
    const handle = entry_type_of(template).?;

    std.debug.assert(handle.len > 0);
    std.debug.assert(sdk_ctx.caller == .anonymous);

    var slugs: std.ArrayList(Shown) = .empty;
    var offset: u32 = 0;

    while (offset < entries_per_route_max) : (offset += term_operations.list_max) {
        const listed = registry.SDK.dispatch(sdk_ctx, term_operations.List, .{
            .taxonomy = handle,
            .order = .created_desc,
            .limit = term_operations.list_max,
            .offset = offset,
            .dimensions = if (place.code.len > 0)
                site_dimensions.asked_in(sdk_ctx, place.code)
            else
                .{},
        }) catch |err| switch (err) {
            error.NotFound => return &.{},
            else => return err,
        };

        const shown = try kept_of(project, arena, template, place, listed.terms);

        for (listed.terms) |term| {
            if (!route_records.holds(shown, term.id)) {
                continue;
            }

            try slugs.append(arena, .{
                .slug = term.slug orelse continue,
                .id = term.id,
                .title = term.title,
                .type = handle,
            });
        }

        if (listed.terms.len < term_operations.list_max) {
            break;
        }
    }

    return slugs.items;
}

/// The type a template's `getEntry` reads, as its source names it; on a `[slug]` route that
/// does not name one, the type its place names, as `getEntry()` reads there.
pub fn entry_type_of(template: *const engine.Template) ?[]const u8 {
    std.debug.assert(template.compiled);
    std.debug.assert(template.rel.len > 0);

    if (template.entry) |read| {
        return read.type_id;
    }

    const at_slug = std.mem.indexOf(u8, template.rel, "[slug]") != null;

    return if (at_slug) engine.routes.position_type(template.rel) else null;
}

fn write_assets(app: *const App, summary: *Summary) !void {
    std.debug.assert(app.css.len > 0);
    std.debug.assert(app.output != null);

    var arena_state = std.heap.ArenaAllocator.init(app.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (app.assets) |file| {
        const path = try std.fmt.allocPrint(arena, "_app/{s}", .{file.path});

        try artifacts.write(app, path, file.data);
        summary.assets += 1;
        summary.bytes += file.data.len;
    }

    try artifacts.write(app, "_app/" ++ context_module.stylesheet, app.css);
    summary.assets += 1;
    summary.bytes += app.css.len;
}

/// Renders a route at `url` to `<url>/index.html`, records what it read, and writes the
/// file unless the bytes are unchanged.
pub fn render_url(
    app: *App,
    project: *const Project,
    route: *const engine.Route,
    url: []const u8,
    params: context_module.Params,
    place: Place,
    when: Write,
) !Rendered {
    std.debug.assert(url.len > 0);
    std.debug.assert(url[0] == '/');

    var arena_state = std.heap.ArenaAllocator.init(app.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recorded: Deps = .{
        .arena = arena,
        .app = app.spec.name,
    };
    const html = try pages.render_page(arena, app, route.template, .{
        .arena = arena,
        .project = project,
        .app = app,
        .params = params,
        .deps = &recorded,
        .place = place,
        .route = route,
    });

    const artifact = try artifacts.name(arena, app, url);

    try app.index.record(artifact, try recorded.checked());

    // What it read is open to some readers and not others: drawn for each visitor, never
    // written; its reads stay recorded, so a change draws it again.
    if (recorded.seen.contains(access_model.reader_key)) {
        try artifacts.remove(app, try artifacts.page_path(arena, url));

        return .{
            .bytes = 0,
            .wrote = false,
            .per_reader = true,
        };
    }

    const unchanged = try app.index.unchanged(artifact, html);

    if (unchanged and when == .when_changed) {
        return .{
            .bytes = html.len,
            .wrote = false,
        };
    }

    try artifacts.write(app, try artifacts.page_path(arena, url), html);

    return .{
        .bytes = html.len,
        .wrote = true,
    };
}

/// Whether a page drawn in the background may still be written: asked inside the write's
/// transaction, so no drop comes between the answer and the file.
pub const Guard = struct {
    context: *anyopaque,
    holds: *const fn (context: *anyopaque) bool,
};

/// What `fill_url` did with a page: written; left, its file already there (its visit built
/// it); not written as it reads what some readers only may (drawn for each visitor); or
/// not written as a change dropped it while it was drawn.
pub const Filled = enum { written, kept, per_reader, spoiled };

/// `render_url` for the background build: the page drawn, then, in one transaction, written
/// whole only when the guard holds and no visit built it meanwhile, with what it read.
pub fn fill_url(
    app: *App,
    project: *const Project,
    route: *const engine.Route,
    url: []const u8,
    params: context_module.Params,
    place: Place,
    guard: Guard,
) !Filled {
    std.debug.assert(url.len > 0);
    std.debug.assert(url[0] == '/');

    var arena_state = std.heap.ArenaAllocator.init(app.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recorded: Deps = .{
        .arena = arena,
        .app = app.spec.name,
    };

    app.built_at = sdk.context.wall_clock_ms(project.io);

    const html = try pages.render_page(arena, app, route.template, .{
        .arena = arena,
        .project = project,
        .app = app,
        .params = params,
        .deps = &recorded,
        .place = place,
        .route = route,
    });
    const artifact = try artifacts.name(arena, app, url);
    const path = try artifacts.page_path(arena, url);
    const keys = try recorded.checked();

    var transaction = try project.connection.transaction();
    defer transaction.rollback();

    if (!guard.holds(guard.context)) {
        return .spoiled;
    }

    if (artifacts.exists(app, path)) {
        return .kept;
    }

    try app.index.record(artifact, keys);

    if (recorded.seen.contains(access_model.reader_key)) {
        try transaction.commit();

        return .per_reader;
    }

    _ = try app.index.unchanged(artifact, html);
    try artifacts.write_whole(app, path, html);
    try transaction.commit();

    return .written;
}

/// The 404 page: built, never indexed, refreshed with every full build.
fn render_404(app: *App, project: *const Project, index: u32) !u64 {
    std.debug.assert(index < app.pages().templates.len);
    std.debug.assert(app.output != null);

    var arena_state = std.heap.ArenaAllocator.init(app.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const html = try pages.render_page(arena, app, index, .{
        .arena = arena,
        .project = project,
        .app = app,
    });

    try artifacts.write(app, "404.html", html);

    return html.len;
}

/// A static island to `_islands/<key>.html`, its reads recorded under its URL.
pub fn render_island(
    app: *App,
    project: *const Project,
    island: *const engine.Island,
    when: Write,
) !Rendered {
    std.debug.assert(!island.dynamic);
    std.debug.assert(island.key.len > 0);

    var arena_state = std.heap.ArenaAllocator.init(app.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recorded: Deps = .{
        .arena = arena,
        .app = app.spec.name,
    };
    const html = try pages.render_fragment(arena, app, island, .{
        .arena = arena,
        .project = project,
        .app = app,
        .deps = &recorded,
    });
    const url = try std.fmt.allocPrint(arena, "{s}{s}", .{ islands_prefix, island.key });
    const artifact = try artifacts.name(arena, app, url);

    try app.index.record(artifact, try recorded.checked());

    // What it read is open to some readers and not others: drawn for each visitor, never
    // written; its reads stay recorded, so a change draws it again.
    if (recorded.seen.contains(access_model.reader_key)) {
        try artifacts.remove(app, try artifacts.page_path(arena, url));

        return .{
            .bytes = 0,
            .wrote = false,
        };
    }

    const unchanged = try app.index.unchanged(artifact, html);

    if (unchanged and when == .when_changed) {
        return .{
            .bytes = html.len,
            .wrote = false,
        };
    }

    try artifacts.write(app, try artifacts.island_path(arena, island.key), html);

    return .{
        .bytes = html.len,
        .wrote = true,
    };
}

const batches_per_drain_max: u32 = 1024;

/// After a full build every pending batch is already reflected in the files.
pub fn drain(project: *const Project) !void {
    std.debug.assert(project.connection.transaction_depth == 0);
    std.debug.assert(project.apps.len > 0);

    const index = project.apps[0].index;
    var arena_state = std.heap.ArenaAllocator.init(project.apps[0].gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const later = sdk.context.wall_clock_ms(project.io) + deps.quiet_ms;
    var batches: u32 = 0;

    while (batches < batches_per_drain_max) : (batches += 1) {
        const batch = (try index.take(arena, later)) orelse return;

        try index.done(batch);
    }
}

pub fn write_sitemap(app: *App, project: *const Project) !void {
    std.debug.assert(app.output != null);
    std.debug.assert(app.url.len > 0);

    var arena_state = std.heap.ArenaAllocator.init(app.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var xml: std.Io.Writer.Allocating = .init(arena);
    const writer = &xml.writer;

    try writer.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" ++
        "<urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\n");

    const listed = try languages.places(project, arena);
    const all: []const Place = if (listed.len == 0) &.{.{}} else listed;

    for (all) |place| {
        for (app.pages().routes) |*route| {
            try sitemap_route(writer, app, project, arena, route, place);
        }
    }

    try writer.writeAll("</urlset>\n");
    try artifacts.write(app, "sitemap.xml", xml.written());
}

/// A route's addresses in one language: its own, or one per record for a `[slug]` route.
fn sitemap_route(
    writer: *std.Io.Writer,
    app: *const App,
    project: *const Project,
    arena: std.mem.Allocator,
    route: *const engine.Route,
    place: Place,
) !void {
    std.debug.assert(route.pattern.len > 0);
    std.debug.assert(app.url.len > 0);

    // A sitemap lists pages: a feed or a robots.txt is not one.
    if (!engine.page_types.is_html(engine.page_types.of_pattern(route.pattern))) {
        return;
    }

    const base = app.url;

    switch (route.kind) {
        .static => {
            const priority: []const u8 = if (route.pattern.len <= 1) "1.0" else "0.8";
            const url = try model_dimension.under(arena, place.address, route.pattern);

            try sitemap_url(writer, base, url, if (route.live) "0.5" else priority);
        },
        .dynamic => {
            for (try slugs_of(app, project, arena, route, place)) |shown| {
                const slug = shown.slug;
                const in_app = try engine.substitute(arena, route.pattern, slug);
                const url = try model_dimension.under(arena, place.address, in_app);

                try sitemap_url(writer, base, url, "0.6");
            }
        },
        .catch_all => {},
    }
}

/// Every page of `app` the sitemap lists, built yet or not, with the facts its providers
/// decide on (`site.Page`), and its not-found page: in every language, in `arena`.
pub fn site_pages(
    app: *const App,
    project: *const Project,
    arena: std.mem.Allocator,
) ![]const sdk.context.SitePage {
    std.debug.assert(app.url.len > 0);
    std.debug.assert(app.spec.name.len > 0);

    var found: std.ArrayList(sdk.context.SitePage) = .empty;
    const listed = try languages.places(project, arena);
    const all: []const Place = if (listed.len == 0) &.{.{}} else listed;

    for (all) |place| {
        for (app.pages().routes) |*route| {
            if (!engine.page_types.is_html(engine.page_types.of_pattern(route.pattern))) {
                continue;
            }

            switch (route.kind) {
                .static => try found.append(arena, .{
                    .page = .{
                        .app = app.spec.name,
                        .path = route.pattern,
                        .language = place.code,
                    },
                    .address = try model_dimension.under(arena, place.address, route.pattern),
                }),
                .dynamic => for (try slugs_of(app, project, arena, route, place)) |shown| {
                    const in_app = try engine.substitute(arena, route.pattern, shown.slug);

                    try found.append(arena, .{
                        .page = .{
                            .app = app.spec.name,
                            .path = in_app,
                            .language = place.code,
                            .type = shown.type,
                            .record = shown.id,
                            .title = shown.title,
                        },
                        .address = try model_dimension.under(arena, place.address, in_app),
                    });
                },
                .catch_all => {},
            }
        }
    }

    if (app.pages().error_404 != null) {
        try found.append(arena, .{
            .page = .{
                .app = app.spec.name,
                .path = "/404",
                .not_found = true,
            },
            .address = "/404",
        });
    }

    return found.items;
}

fn sitemap_url(
    writer: *std.Io.Writer,
    base: []const u8,
    path: []const u8,
    priority: []const u8,
) !void {
    std.debug.assert(path.len > 0);
    std.debug.assert(priority.len == 3);

    try writer.print("  <url>\n    <loc>{s}{s}</loc>\n    <priority>{s}</priority>\n  </url>\n", .{
        base,
        path,
        priority,
    });
}

/// Whether the page at `url` was found to depend on who reads it when it was last drawn
/// for the build: drawn for each visitor, never a file, so a first visit never tries to
/// build it again.
pub fn per_reader(app: *App, arena: std.mem.Allocator, url: []const u8) bool {
    std.debug.assert(url.len > 0);

    const artifact = artifacts.name(arena, app, url) catch return false;
    const keys = app.index.keys_of(arena, artifact) catch return false;

    for (keys) |key| {
        if (std.mem.eql(u8, key, access_model.reader_key)) {
            return true;
        }
    }

    return false;
}

/// The app's pages the index knows as drawn for each visitor, forgotten: a page is marked so
/// when its first visit finds it reading gated content, and is drawn live from then on
/// without recording again; a new build of the app may read otherwise.
fn forget_per_reader(app: *App) !void {
    std.debug.assert(app.output != null);
    std.debug.assert(app.spec.name.len > 0);

    var arena_state = std.heap.ArenaAllocator.init(app.gpa);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const prefix = try std.fmt.allocPrint(arena, "{s}:", .{app.spec.name});
    const marked = app.index.affected(arena, &.{access_model.reader_key}) catch |err| {
        std.log.warn("apps: {s}: pages drawn per visitor not judged again: {t}", .{
            app.spec.name,
            err,
        });

        return;
    };

    for (marked) |artifact| {
        if (std.mem.startsWith(u8, artifact, prefix)) {
            try app.index.forget(artifact);
        }
    }
}
