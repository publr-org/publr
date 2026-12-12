//! `publr site step-back [--to <release>]`: a stopped site left as an earlier release needs it,
//! run by the release it leaves, just before that one starts: the apps an update brought
//! (`update/move.zig`) give way to the ones before them, and each plugin built for a later
//! Publr to the version it ran before. Everything written since stays. An earlier release
//! cannot do this itself: it does not know what came after it.

const std = @import("std");
const server = @import("../server.zig");
const report = @import("../lib/report.zig");
const release = @import("../model/release.zig");
const backup = @import("gate/backup.zig");
const move = @import("update/move.zig");
const refit = @import("../operations/plugin/refit.zig");
const identity = @import("../adapters/rest/identity.zig");
const routes = @import("routes.zig");

const version = @import("../publr/version.zig").version;

pub const command = "step-back";

pub fn handles(args: []const []const u8) bool {
    std.debug.assert(args.len > 0);

    return args.len > 1 and std.mem.eql(u8, args[0], "site") and
        std.mem.eql(u8, args[1], command);
}

pub fn run(init: std.process.Init, db_path: [:0]const u8, args: []const []const u8) !u8 {
    std.debug.assert(handles(args));
    std.debug.assert(db_path.len > 0);

    const named = args.len == 4 and std.mem.eql(u8, args[2], "--to");

    if (!named and args.len != 2) {
        report.err("publr site step-back: --to <an earlier release>; without it, the one " ++
            "this one replaced", .{});
        return 2;
    }

    if (!server.exists(init.io, db_path)) {
        report.err("publr site step-back: no site here ({s})", .{db_path});
        return 2;
    }

    const to = if (named) args[3] else try release_before(init, db_path);

    if (!release.newer(to, version)) {
        report.err("publr site step-back: {s} is not a release before {s}", .{ to, version });
        return 2;
    }

    const apps = try apps_back(init, db_path);
    const plugins = try plugins_back(init, db_path, to);

    report.info("publr: left for Publr {s}: {d} plugins on the versions before{s}\n", .{
        to,
        plugins,
        if (apps) ", the apps before" else "",
    });

    return 0;
}

/// The release whose site this one took over, as the backup it took then says.
fn release_before(init: std.process.Init, db_path: []const u8) ![]const u8 {
    std.debug.assert(db_path.len > 0);

    const arena = init.arena.allocator();
    const site = try backup.Site.of(init.io, arena, db_path, null);

    for (try backup.list(site, arena)) |entry| {
        if (std.mem.eql(u8, entry.about.to, version) and entry.about.from.len > 0) {
            return entry.about.from;
        }
    }

    return error.NoBackup;
}

/// The apps this release's update replaced put back from the backup it took; false when it
/// brought none.
fn apps_back(init: std.process.Init, db_path: []const u8) !bool {
    std.debug.assert(db_path.len > 0);

    const arena = init.arena.allocator();

    if (!try move.took(init.io, arena, db_path, version)) {
        return false;
    }

    const site = try backup.Site.of(init.io, arena, db_path, null);

    for (try backup.list(site, arena)) |entry| {
        if (!std.mem.eql(u8, entry.about.to, version)) {
            continue;
        }

        // Apart from the data folder the project's own items are in `site`; else in `data`.
        for ([_][]const u8{ "site", "data" }) |part| {
            const from = try std.fs.path.join(arena, &.{ entry.path, part });

            try move.lay_apps(init.io, arena, site.project_dir, from);
        }

        try move.forget_taken(init.io, arena, db_path);

        return true;
    }

    return error.NoBackup;
}

fn plugins_back(init: std.process.Init, db_path: [:0]const u8, to: []const u8) !u32 {
    std.debug.assert(to.len > 0);

    var application: server.Server = undefined;
    try application.init(init, db_path);
    defer application.deinit();

    const project: routes.Project = .{
        .connection = &application.connection,
        .auth = &application.auth,
        .io = init.io,
        .db_path = db_path,
        .sandboxed_plugins = application.sandboxed(),
        .plugin_states = &application.plugin_states,
        .files = application.files_of(),
        .scratch = &application.scratch,
        .call_scratch = &application.call_scratch,
        .plugin_memory = &application.plugin_memory,
        .definitions = &application.definitions,
        .languages = &application.languages,
    };
    var ctx = identity.context(&project, init.arena.allocator(), .system);

    return refit.leave_for(&ctx, to);
}
