//! What follows a change, planned by the dependency index every app shares: `flush` between
//! the server's ticks drops the files of the pages the change reached, each built again on
//! its first visit and by the builder beside `serve` (`waiting.zig`, `fill.zig`); `refresh`
//! at startup and in `publr build` brings each app's build up to date with the least work.

const std = @import("std");
const report = @import("../../lib/report.zig");
const sdk = @import("../../sdk.zig");
const deps = @import("../../lib/deps.zig");
const build = @import("build.zig");
const public = @import("public.zig");
const artifacts = @import("artifacts.zig");
const rerender = @import("rerender.zig");
const markers = @import("markers.zig");
const waiting = @import("waiting.zig");
const edge = @import("edge.zig");
const Project = @import("../../server/project.zig").Project;
const state = @import("state.zig");
const App = state.App;

const batches_per_flush_max: u32 = 16;
/// How many batches a startup replays before giving up on the queue and building whole.
const batches_per_refresh_max: u32 = 1024;

/// What `refresh` did: nothing, the artifacts the pending changes reached, or whole apps.
pub const Outcome = enum { current, refreshed, built };

pub const Mode = rerender.Mode;

/// What `refresh` must leave: every page written (`publr build`, a static export), or the
/// folder as `serve` keeps it, where a page a change dropped waits for its first visit.
pub const Wanted = enum { every_page, as_served };

pub const Refreshed = struct {
    outcome: Outcome,
    /// Public files copied independently of generated pages.
    copied: u32 = 0,
    /// Pages and islands whose bytes changed and were written again.
    written: u32 = 0,
    /// Pages and islands the apps or the records no longer have.
    removed: u32 = 0,
    /// The full builds' figures when `outcome` is `built`.
    full: build.Summary = .{},
};

/// Every app's build brought up to date: no work for an app whose marker carries its stamp
/// while no change waits; the pending batches replayed when they do; an app built whole
/// when it has no build, its templates or its address changed, a batch is too wide to plan
/// (`error.FanOutExceeded` is the index refusing, never a failure), or, for `every_page`,
/// `serve` dropped pages from its folder. An app whose build fails is marked unavailable;
/// the others go on.
pub fn refresh(project: *const Project, wanted: Wanted) !Refreshed {
    std.debug.assert(project.connection.transaction_depth == 0);
    std.debug.assert(project.apps.len > 0);

    var result: Refreshed = .{
        .outcome = .current,
    };
    var stale: u32 = 0;

    for (project.apps) |*app| {
        if (app.program == null) {
            continue;
        }

        if (app.output == null) {
            app.open_existing_output();
        }

        const missing = app.output != null and wanted == .every_page and markers.dropped(app);
        const first = app.output == null;

        if (first or !markers.current(app) or missing) {
            add(&result.full, try build_stale(app, project, wanted, first));
            stale += 1;
        } else {
            result.copied += (try public.sync(app)).files;
        }
    }

    if (stale > 0) {
        result.outcome = .built;
    }

    const replayed = replay(project, wanted) catch |err| switch (err) {
        error.FanOutExceeded => return .{
            .outcome = .built,
            .full = try build_every_app(project, wanted),
        },
        else => return err,
    };

    result.written += replayed.written;
    result.removed += replayed.removed;

    if (replayed.too_many) {
        return .{
            .outcome = .built,
            .full = try build_every_app(project, wanted),
        };
    }

    if (result.outcome == .current and (result.written > 0 or result.removed > 0)) {
        result.outcome = .refreshed;
    }

    if (result.written > 0 or result.removed > 0) {
        write_sitemaps(project);
    }

    return result;
}

/// An app whose build is missing or out of date: built whole for an export; for `serve`,
/// its pages dropped at once, each built on its first visit, and left to the builder
/// beside it (`publr pages-run`) to write in the background.
fn build_stale(app: *App, project: *const Project, wanted: Wanted, first: bool) !build.Summary {
    std.debug.assert(project.connection.transaction_depth == 0);
    std.debug.assert(app.program != null);

    if (wanted == .every_page) {
        return build.build_or_fail(app, project);
    }

    const now_ms = sdk.context.wall_clock_ms(project.io);

    _ = try waiting.raise(project.connection, now_ms);

    const summary = build.build_or_fail_pages(app, project, .on_visit);
    const cause = if (first) "The site's first build" else "Templates changed";

    try waiting.dropped(project.connection, cause, now_ms);

    return summary;
}

/// Every app built whole, or for `serve` dropped whole and left to the builder.
fn build_every_app(project: *const Project, wanted: Wanted) !build.Summary {
    std.debug.assert(project.apps.len > 0);

    if (wanted == .every_page) {
        return build.build_all(project);
    }

    try drop_every_app(project, "A change reached every page");

    return .{};
}

fn add(total: *build.Summary, summary: build.Summary) void {
    std.debug.assert(total.pages <= std.math.maxInt(u32) - summary.pages);
    std.debug.assert(total.islands <= std.math.maxInt(u32) - summary.islands);

    total.pages += summary.pages;
    total.islands += summary.islands;
    total.assets += summary.assets;
    total.bytes += summary.bytes;
    total.failed += summary.failed;
}

const Replayed = struct {
    written: u32 = 0,
    removed: u32 = 0,
    too_many: bool = false,
};

/// Every queued change, due now: a quiet period is for a server that keeps running. An
/// export renders the pages each reached; `serve` drops them, for the builder to write.
fn replay(project: *const Project, wanted: Wanted) !Replayed {
    std.debug.assert(project.apps.len > 0);
    std.debug.assert(batches_per_refresh_max > 0);

    const index = project.apps[0].index;
    var arena_state = std.heap.ArenaAllocator.init(project.apps[0].gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const later = sdk.context.wall_clock_ms(project.io) + deps.quiet_ms;
    const mode: Mode = if (wanted == .every_page) .rebuild else .drop;
    var result: Replayed = .{};
    var batches: u32 = 0;

    while (batches < batches_per_refresh_max) : (batches += 1) {
        const batch = (try index.take(arena, later)) orelse return result;
        const counts = try rebuild_batch(project, arena, batch, mode);

        if (mode == .drop and counts.removed > 0) {
            try waiting.dropped(project.connection, waiting.cause_of(batch.keys), later);
        }

        result.written += counts.written;
        result.removed += counts.removed;
    }

    result.too_many = true;

    return result;
}

/// Takes every due batch and drops the files of the pages its plan names, each built again
/// on its first visit; static islands are rendered again. A batch too wide to plan drops
/// every page of every app. Best effort: a failure leaves a line on stderr, never a failed
/// request.
pub fn flush(project: *const Project, now_ms: i64) void {
    std.debug.assert(now_ms >= 0);
    std.debug.assert(project.connection.transaction_depth == 0);

    if (!built(project)) {
        return;
    }

    const index = project.apps[0].index;
    var arena_state = std.heap.ArenaAllocator.init(project.apps[0].gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var batches: u32 = 0;

    while (batches < batches_per_flush_max) : (batches += 1) {
        const batch = (index.take(arena, now_ms) catch return) orelse return;

        const counts = rebuild_batch(project, arena, batch, .drop) catch |err| {
            if (err == error.FanOutExceeded) {
                drop_apps(project);

                return;
            }

            report.err_reason(reason_of(project), "apps: rebuild refused: {s}", .{
                @errorName(err),
            });

            return;
        };

        // A dropped page is missing from the folder until its first visit or the builder
        // writes it: a static export builds the folder whole meanwhile.
        if (counts.removed > 0) {
            mark_dropped(project);
            const cause = waiting.cause_of(batch.keys);

            waiting.dropped(project.connection, cause, now_ms) catch |failure| {
                // Dropped error: said; each page is still built on its first visit.
                report.err_reason(reason_of(project), "apps: background build not asked: {s}", .{
                    @errorName(failure),
                });
            };
        }

        // A change no built page read (an internal record nothing shows) writes nothing.
        if (counts.written > 0 or counts.removed > 0) {
            write_sitemaps(project);
        }
    }
}

/// A change too wide to plan: every app's pages dropped at once, each built again on its
/// first visit, and the queue drained, since no file is left for it to reach. A CDN in
/// front purges every app.
fn drop_apps(project: *const Project) void {
    std.debug.assert(project.apps.len > 0);
    std.debug.assert(project.connection.transaction_depth == 0);

    report.info("apps: a change too wide to plan: every page is built again on its " ++
        "first visit, and in the background\n", .{});

    drop_every_app(project, "A change reached every page") catch |err| {
        report.err_reason(reason_of(project), "apps: pages not dropped: {s}", .{
            @errorName(err),
        });

        return;
    };

    build.drain(project) catch |err| {
        // Dropped error: said; the batches left are planned again on the next tick.
        report.err_reason(reason_of(project), "apps: queue not drained: {s}", .{
            @errorName(err),
        });
    };
    edge.publish_apps(project);
}

/// Every built app's pages dropped, each built on its first visit and by the builder beside
/// `serve`, `cause` saying why. What else a build writes (the 404, static islands, assets,
/// the sitemap) is written now.
pub fn drop_every_app(project: *const Project, cause: []const u8) !void {
    std.debug.assert(project.apps.len > 0);
    std.debug.assert(cause.len > 0);

    const now_ms = sdk.context.wall_clock_ms(project.io);

    _ = try waiting.raise(project.connection, now_ms);

    for (project.apps) |*app| {
        if (app.output != null and app.program != null) {
            _ = build.build_or_fail_pages(app, project, .on_visit);
        }
    }

    try waiting.dropped(project.connection, cause, now_ms);
}

fn mark_dropped(project: *const Project) void {
    std.debug.assert(project.apps.len > 0);
    std.debug.assert(project.connection.transaction_depth == 0);

    for (project.apps) |*app| {
        if (app.output != null) {
            markers.mark_dropped(app);
        }
    }
}

/// Whether a batch waits to be taken: what `serve` asks between ticks.
pub fn due(project: *const Project, now_ms: i64) bool {
    std.debug.assert(now_ms >= 0);

    if (!built(project)) {
        return false;
    }

    const index = project.apps[0].index;

    std.debug.assert(index.options.quiet_ms == deps.quiet_ms);

    return index.due(now_ms) catch false;
}

/// Whether some app is served from a build: only then is there a folder to keep current.
fn built(project: *const Project) bool {
    std.debug.assert(project.apps.len <= 1024);

    for (project.apps) |*app| {
        if (app.output != null) {
            return true;
        }
    }

    return false;
}

const Counts = struct {
    written: u32 = 0,
    removed: u32 = 0,
};

/// One batch through its plan and marked done: each artifact rendered again, or dropped, by
/// the app that wrote it. A plan the index refuses (`error.FanOutExceeded`) leaves the batch
/// waiting for the caller to decide.
fn rebuild_batch(
    project: *const Project,
    arena: std.mem.Allocator,
    batch: deps.Batch,
    mode: Mode,
) !Counts {
    std.debug.assert(batch.no > 0);
    std.debug.assert(project.apps.len > 0);

    const index = project.apps[0].index;
    const started_ms = sdk.context.wall_clock_ms(project.io);
    var counts: Counts = .{};

    // A drop is announced before any file goes, so a page the builder beside `serve` draws
    // now is never written from what the change replaced. A batch that reaches no page (a
    // run of background work stepping) announces nothing.
    const early = if (mode == .drop) try index.plan(arena, batch) else null;

    if (early) |planned| {
        if (planned.len > 0 or names_records(batch.keys)) {
            _ = try waiting.raise(project.connection, started_ms);
        }
    }

    for (project.apps) |*app| {
        // What this batch builds is built now: `Date.now()` in it says so.
        if (app.output != null) {
            app.built_at = started_ms;
        }

        if (app.output != null and app.program != null and app.build_ready) {
            const touched = rerender.record_pages(app, project, arena, batch.keys, mode);

            switch (mode) {
                .rebuild => counts.written += touched,
                .drop => counts.removed += touched,
            }
        }
    }

    const plan = early orelse try index.plan(arena, batch);

    for (plan) |artifact| {
        const outcome = rebuild_artifact(project, arena, .{
            .batch = batch.no,
            .mode = mode,
        }, artifact);

        switch (outcome) {
            .written => counts.written += 1,
            .removed => counts.removed += 1,
            .identical, .failed => {},
        }
    }

    try index.done(batch);

    return counts;
}

/// Whether a batch names a record or a term, whose pages it drops without a plan.
fn names_records(keys: []const []const u8) bool {
    std.debug.assert(keys.len <= 1 << 20);

    for (keys) |key| {
        if (std.mem.startsWith(u8, key, "record:") or std.mem.startsWith(u8, key, "term:")) {
            return true;
        }
    }

    return false;
}

const Step = struct {
    batch: u64,
    mode: Mode,
};

/// The artifact's own app renders it again, or drops it; an artifact of an app this project
/// no longer has is forgotten.
fn rebuild_artifact(
    project: *const Project,
    arena: std.mem.Allocator,
    step: Step,
    artifact: []const u8,
) deps.Outcome {
    std.debug.assert(artifact.len > 0);
    std.debug.assert(step.batch > 0);

    const index = project.apps[0].index;
    const parts = artifacts.split(artifact);
    const app = if (parts) |found| project.find(found.app) else null;

    if (app == null or parts == null) {
        index.forget(artifact) catch |err| {
            std.debug.print("apps: forget {s}: {s}\n", .{ artifact, @errorName(err) });
        };

        return .removed;
    }

    const owner = app.?;

    if (owner.output == null or owner.program == null or !owner.build_ready) {
        return .identical;
    }

    return rerender.artifact(owner, project, arena, step.batch, parts.?.url, step.mode);
}

fn write_sitemaps(project: *const Project) void {
    std.debug.assert(project.apps.len > 0);
    std.debug.assert(project.connection.transaction_depth == 0);

    for (project.apps) |*app| {
        if (app.output == null or app.program == null or !app.build_ready) {
            continue;
        }

        build.write_sitemap(app, project) catch |err| {
            std.debug.print("apps: {s}: sitemap: {s}\n", .{ app.spec.name, @errorName(err) });
        };
    }
}

fn reason_of(project: *const Project) []const u8 {
    std.debug.assert(project.apps.len > 0);

    const reason = project.apps[0].options.diagnostic orelse return "";

    return reason.text();
}
