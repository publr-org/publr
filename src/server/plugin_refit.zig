//! The plugins brought along as a release takes a site over (`serve`'s start, and a check's
//! copy): stepped back to the versions they ran before, moved to the ones a check prepared,
//! or, with none prepared, fetched by a job once the site serves.

const std = @import("std");
const server = @import("../server.zig");
const sdk = @import("../sdk.zig");
const refit = @import("../operations/plugin/refit.zig");
const jobs = @import("../operations/job.zig");
const identity = @import("../adapters/rest/identity.zig");
const routes = @import("routes.zig");
const state = @import("update/state.zig");
const move = @import("update/move.zig");
const backup = @import("gate/backup.zig");
const release = @import("../model/release.zig");
const environment = @import("../lib/environment.zig");

const version = @import("../publr/version.zig").version;

/// Where a check keeps the modules this release needs, `<name>.wasm` each, for the start
/// that takes the site over.
pub fn prepared_dir(arena: std.mem.Allocator, db_path: []const u8, to: []const u8) ![]const u8 {
    std.debug.assert(db_path.len > 0);
    std.debug.assert(to.len > 0);

    return std.fs.path.join(arena, &.{ try state.updates_dir(arena, db_path), "plugins", to });
}

/// Before anything is served: no page is drawn with a plugin missing that a version at hand
/// would bring. Work a computer prepared, once this release's check passed it, is taken in
/// first (its plugins are among the modules the check kept). A plugin that still does not run
/// stays off, as its page says, and the job looks for one that does.
pub fn at_start(
    application: *server.Server,
    project: *const routes.Project,
    gpa: std.mem.Allocator,
    db_path: []const u8,
) !void {
    std.debug.assert(db_path.len > 0);
    std.debug.assert(project.connection.transaction_depth == 0);

    try bring(application, project, gpa, db_path);
}

fn bring(
    application: *server.Server,
    project: *const routes.Project,
    gpa: std.mem.Allocator,
    db_path: []const u8,
) !void {
    std.debug.assert(db_path.len > 0);
    std.debug.assert(project.apps.len == 0);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    // A host moved the site once it checked a copy of it, work and all.
    const hosted = host_managed();
    const work = if (hosted)
        try prepared_work(project.io, arena, db_path)
    else
        try move.checked(project.io, arena, db_path, version);

    if (work) |from| {
        const site = try backup.Site.of(project.io, arena, db_path, null);

        try move.lay_apps(project.io, arena, site.project_dir, from);
    }

    defer noted(project.io, arena, db_path, work != null);

    if (application.sandboxed_plugins.not_loaded.items.len == 0 and work == null) {
        return;
    }

    const kept = try prepared_dir(arena, db_path, version);
    // A check keeps every module the release needs, those of the work sent too.
    const modules = if (work != null and !server.exists(project.io, kept))
        try std.fs.path.join(arena, &.{ work.?, move.plugins })
    else
        kept;

    // The apps are in: a plugin that cannot be brought is off, as its page says, and the job
    // looks again.
    const fitting: Fitting = .{
        .modules = modules,
        .hosted = hosted,
    };

    // Dropped error: said; the site serves with the plugins that run.
    fit_plugins(application, project, arena, fitting) catch |err| {
        std.log.err("plugins: not brought to versions this Publr runs: {t}", .{err});
    };
}

/// The work taken in no longer waits.
fn noted(io: std.Io, arena: std.mem.Allocator, db_path: []const u8, taken: bool) void {
    std.debug.assert(db_path.len > 0);

    if (!taken) {
        return;
    }

    // Dropped error: said; laid in again at the next start, it is the same work.
    move.take(io, arena, db_path, version) catch |err| {
        std.log.err("the work taken in is still noted as waiting: {t}", .{err});
    };
}

const Fitting = struct {
    modules: []const u8,
    hosted: bool,
};

fn fit_plugins(
    application: *server.Server,
    project: *const routes.Project,
    arena: std.mem.Allocator,
    fitting: Fitting,
) !void {
    std.debug.assert(fitting.modules.len > 0);
    std.debug.assert(project.connection.transaction_depth == 0);

    var ctx = identity.context(project, arena, .system);

    if (try refit.step_back(&ctx) > 0) {
        try application.sandboxed_plugins.load_all(&application.connection);
    }

    if (server.exists(project.io, fitting.modules)) {
        const moved = try refit.from_folder(&ctx, fitting.modules);

        if (moved > 0) {
            try application.sandboxed_plugins.load_all(&application.connection);
        }
    }

    // The host waits for this start, and holds the visitors: what the marketplace has is
    // brought now, so none of them meets the site without it.
    if (fitting.hosted and application.sandboxed_plugins.not_loaded.items.len > 0) {
        ctx.job = "plugin_refit";
        defer ctx.job = "";

        if ((try refit.run(&ctx, .{})).moved.len > 0) {
            try application.sandboxed_plugins.load_all(&application.connection);
        }
    }

    if (application.sandboxed_plugins.not_loaded.items.len > 0) {
        try jobs.enqueue(&ctx, "plugin_refit", struct {}{});
    }
}

/// Whether a host moves this site between releases (`PUBLR_UPDATES=managed`, Publr Cloud).
fn host_managed() bool {
    const given = environment.get("PUBLR_UPDATES") orelse return false;

    std.debug.assert(given.len <= 1 << 16);

    return std.mem.eql(u8, given, "managed");
}

/// The work a computer prepared for this release or one before it, its folder, while the
/// site's apps are still the ones it was made on; null when none waits.
pub fn prepared_work(io: std.Io, arena: std.mem.Allocator, db_path: []const u8) !?[]const u8 {
    std.debug.assert(db_path.len > 0);

    const about = try move.waiting(io, arena, db_path) orelse return null;

    if (release.newer(version, about.publr)) {
        return null;
    }

    const site = try backup.Site.of(io, arena, db_path, null);
    const now = try move.digest_of(io, arena, try move.apps_of(arena, site));

    return if (std.mem.eql(u8, now, about.apps_were)) try move.folder(arena, db_path) else null;
}
