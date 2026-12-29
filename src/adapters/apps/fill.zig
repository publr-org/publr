//! The background build, run by the builder beside `serve` (`publr pages-run`): every page
//! of every built app whose file is missing, because a change dropped it or the app was
//! built for first visits, drawn and written one at a time and reported as one run of
//! background work, "Rebuilding pages". Visits keep building the pages they ask for first;
//! a page a visit built meanwhile is left as it is, and one a change dropped while it was
//! drawn waits for the next pass.
const std = @import("std");
const engine = @import("../../template.zig");
const db = @import("../../lib/db.zig");
const sdk = @import("../../sdk.zig");
const report = @import("../../lib/report.zig");
const build = @import("build.zig");
const artifacts = @import("artifacts.zig");
const languages = @import("languages.zig");
const markers = @import("markers.zig");
const waiting = @import("waiting.zig");
const context_module = @import("context.zig");
const model_dimension = @import("../../model/dimension.zig");
const identity = @import("../rest/identity.zig");
const background_work = @import("../../sdk/background_work.zig");
const store = @import("../../store.zig");
const Project = @import("../../server/project.zig").Project;
const App = @import("state.zig").App;
const Place = model_dimension.Place;

/// What the run says it does.
pub const label = "Rebuilding pages";

/// The most pages one pass writes; past it, the next pass goes on.
pub const pages_max: u32 = 100_000;

/// What a pass did.
pub const Pass = struct {
    /// Pages found missing when it began.
    total: u32 = 0,
    written: u32 = 0,
    failed: u32 = 0,
    /// Not written: a change dropped them while they were drawn. The next pass has them.
    spoiled: u32 = 0,
    /// Ended before its last page: `serve` ended, or the apps changed under it.
    stopped: bool = false,
};

/// Asked before each page: whether the pass must end now, and why, as people read it.
pub const Stop = struct {
    context: *anyopaque,
    asked: *const fn (context: *anyopaque) ?[]const u8,
};

/// A page whose file is missing.
const Page = struct {
    app: *App,
    route: *const engine.Route,
    url: []const u8,
    slug: ?[]const u8,
    place: Place,
};

/// One pass over every page missing now. Once it reached its end, the folder is whole up to
/// the generation it began at: pages a later change dropped make `serve` ask again.
pub fn pass(project: *const Project, gpa: std.mem.Allocator, stop: Stop) !Pass {
    std.debug.assert(project.connection.transaction_depth == 0);
    std.debug.assert(pages_max > 0);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    // The pass reads its definitions as one call: a schema change while it builds frees
    // nothing a page may still hold.
    const began = sdk.definition_cache.begun(project.definitions, arena);
    defer if (began) |cache| cache.end();

    const connection = project.connection;
    const started = waiting.generation(connection);
    const pages = try missing(project, arena);
    var result: Pass = .{
        .total = @intCast(pages.len),
    };

    if (pages.len > 0) {
        try write(project, gpa, pages, waiting.cause_said(connection, arena), &result, stop);
    }

    if (result.stopped or result.spoiled > 0) {
        return result;
    }

    try waiting.filled(connection, started, sdk.context.wall_clock_ms(project.io));

    // A page that failed is still missing: its visit tries it again, and an export builds
    // the folder whole.
    if (result.failed == 0 and pages.len < pages_max) {
        for (project.apps) |*app| {
            if (app.output != null) {
                markers.clear_dropped(app);
            }
        }
    }

    return result;
}

/// Every page a full build writes whose file is not there, in the order a build writes them;
/// pages drawn for each visitor are never files, so never missing.
fn missing(project: *const Project, arena: std.mem.Allocator) ![]const Page {
    std.debug.assert(project.apps.len <= 1 << 16);

    var found: std.ArrayList(Page) = .empty;
    const listed = try languages.places(project, arena);
    const all: []const Place = if (listed.len == 0) &.{.{}} else listed;

    for (project.apps) |*app| {
        if (app.output == null or !app.build_ready or app.options.on_demand) {
            continue;
        }

        const program = app.program orelse continue;

        for (all) |place| {
            for (program.routes) |*route| {
                if (route.live or route.isr) {
                    continue;
                }

                try missing_of_route(project, arena, app, route, place, &found);
            }
        }
    }

    return found.items;
}

fn missing_of_route(
    project: *const Project,
    arena: std.mem.Allocator,
    app: *App,
    route: *const engine.Route,
    place: Place,
    found: *std.ArrayList(Page),
) !void {
    std.debug.assert(!route.live);
    std.debug.assert(route.pattern.len > 0);

    switch (route.kind) {
        .static => {
            const url = try model_dimension.under(arena, place.address, route.pattern);

            try add_missing(arena, found, .{
                .app = app,
                .route = route,
                .url = url,
                .slug = null,
                .place = place,
            });
        },
        .dynamic => {
            const slugs = try build.slugs_of(app, project, arena, route, place);

            for (slugs) |shown| {
                const in_app = try engine.substitute(arena, route.pattern, shown.slug);

                try add_missing(arena, found, .{
                    .app = app,
                    .route = route,
                    .url = try model_dimension.under(arena, place.address, in_app),
                    .slug = shown.slug,
                    .place = place,
                });
            }
        },
        .catch_all => {},
    }
}

fn add_missing(arena: std.mem.Allocator, found: *std.ArrayList(Page), page: Page) !void {
    std.debug.assert(page.url.len > 0);
    std.debug.assert(page.app.output != null);

    if (found.items.len >= pages_max) {
        return;
    }

    if (artifacts.exists(page.app, try artifacts.page_path(arena, page.url))) {
        return;
    }

    if (build.per_reader(page.app, arena, page.url)) {
        return;
    }

    try found.append(arena, page);
}

/// The pages written one at a time as one run of background work.
fn write(
    project: *const Project,
    gpa: std.mem.Allocator,
    pages: []const Page,
    cause: []const u8,
    result: *Pass,
    stop: Stop,
) !void {
    std.debug.assert(pages.len > 0);
    std.debug.assert(pages.len <= pages_max);

    // Each step's reads go to an arena given back after it: a pass of thousands of pages
    // holds no more than one step's.
    var step_arena = std.heap.ArenaAllocator.init(gpa);
    defer step_arena.deinit();

    var ctx = identity.context(project, step_arena.allocator(), .system);
    const id = try background_work.start(&ctx, .{
        .label = label,
        .cause = cause,
        .total = @intCast(pages.len),
    });

    for (pages, 1..) |page, done| {
        _ = step_arena.reset(.retain_capacity);
        ctx.now_ms = sdk.context.wall_clock_ms(project.io);

        if (stop.asked(stop.context)) |why| {
            result.stopped = true;
            report.info("publr: background build {s}\n", .{why});
            break;
        }

        write_page(project, page, result) catch |err| {
            result.failed += 1;
            failed_page(&ctx, id, page, err);
        };

        // Dropped error: progress not said; the run's end says it.
        background_work.step(&ctx, id, @intCast(done), 0) catch |err| {
            std.log.warn("pages: progress not kept: {t}", .{err});
        };
    }

    _ = step_arena.reset(.retain_capacity);
    ctx.now_ms = sdk.context.wall_clock_ms(project.io);
    try background_work.finish(&ctx, id, if (result.stopped) .stopped else .done);
}

/// A page that did not build: why, on the run's item and in the errors list (`publr errors
/// list`), where an agent that loaded the apps looks for it.
fn failed_page(ctx: *sdk.Ctx, id: i64, page: Page, err: anyerror) void {
    std.debug.assert(id > 0);
    std.debug.assert(page.url.len > 0);

    const said = if (page.app.options.diagnostic) |reason| reason.text() else "";
    const why = if (said.len > 0) said else @errorName(err);

    // Dropped error: said in the log; the run still ends as failed, from its count.
    background_work.fail_item(ctx, id, page.url, why) catch |kept| {
        std.log.warn("pages: {s}: failure not kept: {t}", .{ page.url, kept });
    };

    var buffer: [report.message_len_max]u8 = undefined;
    const message = report.format_bounded(&buffer, "page {s} did not build: {s}", .{
        page.url,
        why,
    });

    const appended = store.errors.append(ctx.db, .{
        .id = 0,
        .at = ctx.now_ms,
        .actor = "system",
        .app = page.app.spec.name,
        .operation = "apps.build",
        .input = "",
        .calls = "[]",
        .@"error" = @errorName(err),
        .message = message,
        .failed_in = "",
    });

    // Dropped error: said in the log; the run item above keeps it too.
    appended catch |kept| {
        std.log.warn("pages: {s}: not written to the errors list: {t}", .{ page.url, kept });
    };
}

/// The generation a page was drawn under: it is written only while that one holds.
const Drawn = struct {
    connection: *db.Db,
    generation: u64,

    fn holds(context: *anyopaque) bool {
        const drawn: *Drawn = @ptrCast(@alignCast(context));

        std.debug.assert(drawn.generation <= std.math.maxInt(u64) - 1);

        return waiting.generation(drawn.connection) == drawn.generation;
    }
};

fn write_page(project: *const Project, page: Page, result: *Pass) !void {
    std.debug.assert(page.url.len > 0);
    std.debug.assert(page.app.output != null);

    var drawn: Drawn = .{
        .connection = project.connection,
        .generation = waiting.generation(project.connection),
    };
    const params: context_module.Params = .{
        .slug = page.slug,
    };
    const guard: build.Guard = .{
        .context = &drawn,
        .holds = Drawn.holds,
    };
    const app = page.app;
    const drawing = build.fill_url(app, project, page.route, page.url, params, page.place, guard);
    const filled = drawing catch |err| switch (err) {
        // Its record went while the pass ran: the change that took it dropped the page.
        error.EntryNotFound => return,
        else => return err,
    };

    switch (filled) {
        .written => result.written += 1,
        .spoiled => result.spoiled += 1,
        .kept, .per_reader => {},
    }
}
