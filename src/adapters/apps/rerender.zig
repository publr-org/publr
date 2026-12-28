const std = @import("std");
const route_records = @import("route_records.zig");
const site_dimensions = @import("../../operations/dimensions.zig");
const report_module = @import("../../lib/report.zig");
const registry = @import("../../server/registry.zig");
const identity_module = @import("../rest/identity.zig");
const record_operations = @import("../../operations/record.zig");
const term_operations = @import("../../operations/term.zig");
const sdk = @import("../../sdk.zig");
const deps = @import("../../lib/deps.zig");
const engine = @import("../../template.zig");
const context_module = @import("context.zig");
const build = @import("build.zig");
const artifacts = @import("artifacts.zig");
const languages = @import("languages.zig");
const model_dimension = @import("../../model/dimension.zig");
const Place = model_dimension.Place;
const Project = @import("../../server/project.zig").Project;
const App = @import("state.zig").App;

const islands_prefix = context_module.islands_prefix;

/// What a change does to the pages it reached: renders them again now (a build: `publr
/// build`, `serve` bringing its folder up to date at startup), or drops their files, each
/// built again on its first visit (`serve` after a change). Static islands are rendered
/// again either way.
pub const Mode = enum { rebuild, drop };

/// Renders the page or the static island `url` names in `app` again, or drops the page's
/// file under `.drop`. A page whose entry is gone, or an artifact the app no longer has, is
/// removed and forgotten.
pub fn artifact(
    app: *App,
    project: *const Project,
    arena: std.mem.Allocator,
    batch: u64,
    url: []const u8,
    mode: Mode,
) deps.Outcome {
    std.debug.assert(url.len > 0);
    std.debug.assert(batch > 0);

    const program = app.pages();

    if (std.mem.startsWith(u8, url, islands_prefix)) {
        return island(app, project, arena, batch, url);
    }

    const located = locate(project, arena, url);
    const matched = program.match(located.path) orelse {
        remove_url(app, arena, url);

        return report(app, batch, url, .removed, "no route");
    };

    if (matched.route.live or matched.route.kind == .catch_all) {
        remove_url(app, arena, url);

        return report(app, batch, url, .removed, "rendered per request");
    }

    // Built on its first visit: dropped now, built again when it is next asked for. Never
    // served from a file older than the change.
    if (matched.route.isr or app.options.on_demand or mode == .drop) {
        remove_url(app, arena, url);

        return report(app, batch, url, .removed, "built again on its next visit");
    }

    // Only a `[slug]` page has a record to lose; anywhere else "not found" is a failed
    // render, and the file it had stays.
    const params: context_module.Params = .{
        .slug = matched.slug,
    };
    const place = located.place;
    const route = matched.route;
    const rendered = build.render_url(app, project, route, url, params, place, .when_changed);
    const result = rendered catch |err| {
        if (err == error.EntryNotFound and matched.slug != null) {
            remove_url(app, arena, url);

            return report(app, batch, url, .removed, "its record is gone");
        }

        return report(app, batch, url, .failed, @errorName(err));
    };

    return report(app, batch, url, if (result.wrote) .written else .identical, "");
}

fn island(
    app: *App,
    project: *const Project,
    arena: std.mem.Allocator,
    batch: u64,
    url: []const u8,
) deps.Outcome {
    std.debug.assert(std.mem.startsWith(u8, url, islands_prefix));
    std.debug.assert(batch > 0);

    const key = url[islands_prefix.len..];

    if (app.pages().find_island(key)) |found| {
        if (!found.dynamic and !app.options.on_demand) {
            const rendered = build.render_island(app, project, found, .when_changed);
            const result = rendered catch |err| {
                return report(app, batch, url, .failed, @errorName(err));
            };
            const outcome: deps.Outcome = if (result.wrote) .written else .identical;

            return report(app, batch, url, outcome, "");
        }
    }

    remove_island(app, arena, key);

    return report(app, batch, url, .removed, "");
}

const Located = struct {
    path: []const u8,
    place: Place,
};

/// A built page's address as its language and the app's own path: `/pl/about` is `/about`
/// in Polish.
fn locate(project: *const Project, arena: std.mem.Allocator, url: []const u8) Located {
    std.debug.assert(url.len > 0);
    std.debug.assert(url[0] == '/');

    const all = languages.places(project, arena) catch &.{};

    for (all) |place| {
        if (place.address.len < 2) {
            continue;
        }

        if (model_dimension.beneath(place.address, url)) |rest| {
            return .{
                .path = rest,
                .place = place,
            };
        }
    }

    return .{
        .path = url,
        .place = if (all.len > 0) all[0] else .{},
    };
}

/// The observer's window into a rebuild. A removal or a failure is always said: a file
/// that vanished is what someone will ask about; the rest only under `log`.
fn report(
    app: *const App,
    batch: u64,
    url: []const u8,
    outcome: deps.Outcome,
    detail: []const u8,
) deps.Outcome {
    std.debug.assert(url.len > 0);
    std.debug.assert(batch > 0);

    var buffer: [artifacts.path_len_max + 64]u8 = undefined;
    const name = std.fmt.bufPrint(&buffer, "{s}:{s}", .{ app.spec.name, url }) catch url;

    app.index.executed(batch, name, outcome, detail);

    if (outcome == .failed) {
        std.debug.print("apps: rebuilt {s}: {s} {s}\n", .{ name, @tagName(outcome), detail });
    } else if (app.options.log or outcome == .removed) {
        report_module.info("apps: rebuilt {s}: {s} {s}\n", .{ name, @tagName(outcome), detail });
    }

    return outcome;
}

/// A record (or term) that was just published has a page no plan can name yet: for every
/// changed record or term still readable by a visitor, its own routes in `app` are rendered
/// outright (unchanged bytes are not written), before the batch is planned like any other.
/// Under `.drop` nothing is rendered: whatever stands at those addresses is dropped (a CDN
/// purges the 404 it kept there), and the first visit builds the page. How many were
/// written, or dropped.
pub fn record_pages(
    app: *App,
    project: *const Project,
    arena: std.mem.Allocator,
    keys: []const []const u8,
    mode: Mode,
) u32 {
    std.debug.assert(app.output != null);
    std.debug.assert(keys.len <= app.index.options.queue_cap);

    const prefix = "record:";
    const term_prefix = "term:";
    var written: u32 = 0;

    for (keys) |key| {
        const term = std.mem.startsWith(u8, key, term_prefix);

        if (!term and !std.mem.startsWith(u8, key, prefix)) {
            continue;
        }

        const id = if (term) key[term_prefix.len..] else key[prefix.len..];
        const listed = languages.places(project, arena) catch &.{};
        const all: []const Place = if (listed.len == 0) &.{.{}} else listed;

        for (all) |place| {
            var sdk_ctx = identity_module.context(project, arena, .anonymous);
            const got = live_of(&sdk_ctx, id, term, place) catch continue;
            const slug = got.slug orelse continue;

            written += routes_of(app, project, arena, .{
                .type_handle = got.type,
                .id = got.id,
                .slug = slug,
                .place = place,
                .mode = mode,
            });
        }
    }

    return written;
}

/// The live record (or term) `id` as a visitor reads it in `place`.
fn live_of(sdk_ctx: *sdk.Ctx, id: []const u8, term: bool, place: Place) !record_operations.Record {
    std.debug.assert(id.len > 0);
    std.debug.assert(sdk_ctx.caller == .anonymous);

    const dimensions: sdk.Dimensions = if (place.code.len > 0)
        site_dimensions.asked_in(sdk_ctx, place.code)
    else
        .{};

    if (term) {
        const got = try registry.SDK.dispatch(sdk_ctx, term_operations.Get, .{
            .id = id,
            .dimensions = dimensions,
        });

        return got.term;
    }

    const got = try registry.SDK.dispatch(sdk_ctx, record_operations.Get, .{
        .id = id,
        .dimensions = dimensions,
    });

    return got.record;
}

const Own = struct {
    type_handle: []const u8,
    id: []const u8,
    slug: []const u8,
    place: Place,
    mode: Mode,
};

/// The record's pages again: each `[slug]` route whose template reads the record's type, never
/// another type's route that happens to take the same slug.
fn routes_of(app: *App, project: *const Project, arena: std.mem.Allocator, own: Own) u32 {
    const slug = own.slug;
    const place = own.place;

    std.debug.assert(slug.len > 0);
    std.debug.assert(own.type_handle.len > 0);
    std.debug.assert(app.output != null);

    var written: u32 = 0;

    for (app.pages().routes) |*route| {
        // A new record's page is built now only where pages are built ahead of time.
        if (route.kind != .dynamic or route.live or route.isr or app.options.on_demand) {
            continue;
        }

        const read = build.entry_type_of(&app.pages().templates[route.template]) orelse continue;

        if (!std.mem.eql(u8, read, own.type_handle)) {
            continue;
        }

        const in_app = engine.substitute(arena, route.pattern, slug) catch return written;
        const url = model_dimension.under(arena, place.address, in_app) catch return written;

        if (own.mode == .drop) {
            remove_url(app, arena, url);
            written += 1;

            continue;
        }

        // One the route's `where` leaves out has no page; one it had goes with the plan.
        const template = &app.pages().templates[route.template];
        const asked = route_records.shows(project, arena, template, place.code, own.id);
        // Dropped error: said; the page is built on its first visit, or by the next build.
        const shown = asked catch |err| {
            report_module.err_reason(reason_of(app), "apps: {s}: {s}: {s}", .{
                app.spec.name,
                url,
                @errorName(err),
            });

            continue;
        };

        if (!shown) {
            continue;
        }

        const params: context_module.Params = .{
            .slug = slug,
        };
        const rendered = build.render_url(app, project, route, url, params, place, .when_changed);
        const result = rendered catch |err| {
            report_module.err_reason(reason_of(app), "apps: {s}: {s}: {s}", .{
                app.spec.name,
                url,
                @errorName(err),
            });

            continue;
        };

        if (result.wrote) {
            written += 1;
        }
    }

    return written;
}

fn remove_url(app: *App, arena: std.mem.Allocator, url: []const u8) void {
    std.debug.assert(url.len > 0);
    std.debug.assert(app.output != null);

    // The page's own file only: `/posts` going leaves `/posts/hello` where it is.
    const path = artifacts.page_path(arena, url) catch |err| return report_removal(url, err);

    app.output.?.deleteFile(app.io, path) catch |err| report_removal(url, err);
    forget(app, arena, url);
}

fn remove_island(app: *App, arena: std.mem.Allocator, key: []const u8) void {
    std.debug.assert(key.len > 0);
    std.debug.assert(app.output != null);

    const out = app.output.?;
    const path = artifacts.island_path(arena, key) catch return;
    const url = std.fmt.allocPrint(arena, "{s}{s}", .{ islands_prefix, key }) catch return;

    out.deleteFile(app.io, path) catch |err| report_removal(url, err);
    forget(app, arena, url);
}

fn forget(app: *App, arena: std.mem.Allocator, url: []const u8) void {
    std.debug.assert(url.len > 0);
    std.debug.assert(url[0] == '/');

    const name = artifacts.name(arena, app, url) catch return;

    app.index.forget(name) catch |err| {
        std.debug.print("apps: forget {s}: {s}\n", .{ name, @errorName(err) });
    };
}

/// A file that was already gone is what removal wanted; anything else is said.
fn report_removal(url: []const u8, err: anyerror) void {
    std.debug.assert(url.len > 0);
    std.debug.assert(@errorName(err).len > 0);

    if (err != error.FileNotFound) {
        std.debug.print("apps: remove {s}: {s}\n", .{ url, @errorName(err) });
    }
}

fn reason_of(app: *const App) []const u8 {
    std.debug.assert(app.spec.name.len > 0);

    return if (app.options.diagnostic) |reason| reason.text() else "";
}
