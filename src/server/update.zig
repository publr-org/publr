//! Updating the Publr a site runs, from `serve`: the hook the `update` operations reach,
//! the restart in place once a new binary is swapped in, and the way back when it cannot
//! start. The work itself runs in its own process (`update/run.zig`).

const std = @import("std");
const sdk_context = @import("../sdk/context.zig");
const report = @import("../lib/report.zig");
const state_module = @import("update/state.zig");
const fetch_module = @import("update/fetch.zig");
const backup = @import("gate/backup.zig");
const move = @import("update/move.zig");
const http = @import("../lib/http.zig");
const operator = @import("operator.zig");
const Project = @import("project.zig").Project;

pub const run = @import("update/run.zig").run;
pub const state = state_module;
pub const fetch = fetch_module;

pub const Updater = struct {
    io: std.Io,
    db_path: []const u8,
    managed: bool,
    /// `serve --auto-update patch`.
    auto: bool = false,
    /// When the next daily look for a patch is due; the first a minute after start.
    auto_due_ms: i64 = 0,
    executable: []const u8 = "",

    pub fn hook(updater: *Updater, arena: std.mem.Allocator) !sdk_context.Updater {
        std.debug.assert(updater.db_path.len > 0);
        std.debug.assert(updater.executable.len == 0);

        updater.executable = try std.process.executablePathAlloc(updater.io, arena);

        return .{
            .context = updater,
            .managed = updater.managed,
            .start = start,
            .status = status,
            .releases = releases,
        };
    }

    fn of(context: *anyopaque) *Updater {
        const updater: *Updater = @ptrCast(@alignCast(context));

        std.debug.assert(updater.db_path.len > 0);

        return updater;
    }

    fn start(
        context: *anyopaque,
        action: sdk_context.UpdateAction,
        version: []const u8,
    ) ?[]const u8 {
        const updater = of(context);

        std.debug.assert(version.len > 0);

        if (updater.managed) {
            return "Publr Cloud keeps this site's Publr up to date";
        }

        var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const now_ms = @import("../sdk.zig").context.wall_clock_ms(updater.io);

        const kept = state_module.read_or_fail(updater.io, arena, updater.db_path) catch {
            return "The update's state could not be read: nothing was started";
        };

        if (kept.running(now_ms)) {
            return "An update is already on its way";
        }

        const flag = switch (action) {
            .apply => "--to",
            .apply_anyway => "--to-anyway",
        };

        updater.spawn(arena, flag, version) catch |err| {
            std.log.warn("update {s} {s}: {t}", .{ flag, version, err });
            return "The update could not be started";
        };

        return null;
    }

    /// Once a day, the newest patch of this minor, when there is one: the process looks,
    /// and updates only if it finds one.
    pub fn tick(updater: *Updater, now_ms: i64) void {
        std.debug.assert(updater.auto);
        std.debug.assert(now_ms > 0);

        if (updater.auto_due_ms == 0) {
            updater.auto_due_ms = now_ms + std.time.ms_per_min;
            return;
        }

        if (now_ms < updater.auto_due_ms or updater.managed) {
            return;
        }

        updater.auto_due_ms = now_ms + std.time.ms_per_day;

        var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena_state.deinit();

        const found = state_module.read(updater.io, arena_state.allocator(), updater.db_path);

        if (found.running(now_ms)) {
            return;
        }

        updater.spawn(arena_state.allocator(), "--auto", "patch") catch |err| {
            std.log.warn("auto-update: {t}", .{err});
        };
    }

    fn spawn(
        updater: *Updater,
        arena: std.mem.Allocator,
        flag: []const u8,
        version: []const u8,
    ) !void {
        std.debug.assert(flag.len > 0);
        std.debug.assert(updater.executable.len > 0);

        const dir = try state_module.updates_dir(arena, updater.db_path);
        const log_path = try std.fmt.allocPrint(arena, "{s}/{s}.log", .{ dir, version });
        const cwd = std.Io.Dir.cwd();

        try cwd.createDirPath(updater.io, dir);

        // A daily look for a patch says nothing until it finds one to apply; a look for
        // releases keeps what it finds apart.
        const updating = std.mem.startsWith(u8, flag, "--to");

        if (updating) {
            try state_module.write(updater.io, arena, updater.db_path, .{
                .step = "starting",
                .target = version,
                .started_ms = @import("../sdk.zig").context.wall_clock_ms(updater.io),
            });
        }

        var log = try cwd.createFile(updater.io, log_path, .{});
        defer log.close(updater.io);

        // Not waited for: it outlives this request, and restarts this server when done.
        _ = try std.process.spawn(updater.io, .{
            .argv = &.{ updater.executable, "--db", updater.db_path, "update-run", flag, version },
            .stdin = .ignore,
            .stdout = .{
                .file = log,
            },
            .stderr = .{
                .file = log,
            },
        });
    }

    fn status(context: *anyopaque, arena: std.mem.Allocator) sdk_context.UpdateStatus {
        const updater = of(context);
        const found = state_module.read(updater.io, arena, updater.db_path);

        std.debug.assert(found.step.len > 0);

        var status_out = found.status();

        status_out.backups = backups_of(updater, arena) catch &.{};
        // Dropped error: said; the rest of the status stands without it.
        status_out.prepared = prepared_of(updater, arena) catch |err| blk: {
            std.log.warn("update: the work sent for it could not be read: {t}", .{err});
            break :blk null;
        };

        return status_out;
    }

    fn prepared_of(updater: *Updater, arena: std.mem.Allocator) !?sdk_context.UpdatePrepared {
        std.debug.assert(updater.db_path.len > 0);

        const about = try move.waiting(updater.io, arena, updater.db_path) orelse return null;

        return .{
            .publr = about.publr,
            .by = about.by,
            .at_ms = about.at_ms,
        };
    }

    fn backups_of(updater: *Updater, arena: std.mem.Allocator) ![]const sdk_context.UpdateBackup {
        std.debug.assert(updater.db_path.len > 0);

        const site = try backup.Site.of(updater.io, arena, updater.db_path, null);
        const entries = try backup.list(site, arena);
        const out = try arena.alloc(sdk_context.UpdateBackup, entries.len);

        for (entries, out) |entry, *item| {
            item.* = .{
                .name = entry.name,
                .from = entry.about.from,
                .to = entry.about.to,
                .at_ms = entry.about.at_ms,
            };
        }

        return out;
    }

    fn releases(context: *anyopaque, arena: std.mem.Allocator) sdk_context.Releases {
        const updater = of(context);
        const now_ms = @import("../sdk.zig").context.wall_clock_ms(updater.io);
        var looked = state_module.read_looked(updater.io, arena, updater.db_path);

        std.debug.assert(updater.db_path.len > 0);

        if (looked.due(now_ms)) {
            looked.started_ms = now_ms;
            updater.look(arena, looked) catch |err| {
                std.log.warn("looking for releases: {t}", .{err});
                looked.started_ms = 0;
            };
        }

        return .{
            .releases = looked.releases,
            .looking = looked.looking(now_ms),
            .problem = looked.problem,
        };
    }

    /// `update-run --look releases` started, marked as on its way so one runs at a time.
    fn look(updater: *Updater, arena: std.mem.Allocator, looked: state_module.Looked) !void {
        std.debug.assert(looked.started_ms > 0);

        try state_module.write_looked(updater.io, arena, updater.db_path, looked);
        try updater.spawn(arena, "--look", "releases");
    }
};

pub const restart_route = "/_publr/restart";

/// `POST /_publr/restart`, from the update process next to this server once it swapped the
/// binary: the server stops at its next tick and becomes the new one (`restart`).
pub fn handle_restart(
    request: *http.Request,
    response: *http.Response,
    ctx: *http.Context,
) http.Error!void {
    const project = Project.of(ctx);

    if (!operator.authorized(request, project)) {
        return response.text(.forbidden, "Forbidden");
    }

    std.debug.assert(project.operator_key != null);

    project.restart_requested = true;
    project.stop_requested = true;

    return response.json(.ok, .{
        .restarting = true,
    });
}

/// The first start after a swap serves: the marker goes, and the update is done.
pub fn served(io: std.Io, arena: std.mem.Allocator, db_path: []const u8, version: []const u8) void {
    std.debug.assert(db_path.len > 0);

    const marker = state_module.read_marker(io, arena, db_path) orelse return;
    const message = done_message(arena, version, marker) catch "Updated";

    state_module.write(io, arena, db_path, .{
        .step = "done",
        .target = version,
        .message = message,
        .started_ms = 1,
    }) catch |err| std.log.warn("update state: {t}", .{err});
    state_module.remove_marker(io, arena, db_path) catch |err| {
        std.log.warn("update marker: {t}", .{err});
    };
    report.info("publr: {s}\n", .{message});
}

/// What an update says once it is done. A site whose tests could not run on the copy moved all
/// the same, and says so.
fn done_message(
    arena: std.mem.Allocator,
    version: []const u8,
    marker: state_module.Marker,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(version.len > 0);

    if (marker.tests_not_run.len == 0) {
        return std.fmt.allocPrint(arena, "Updated to {s} (from {s})", .{
            version,
            marker.previous_version,
        });
    }

    const words = "Updated to {s} (from {s}). The site's tests were not run: {s}";

    return std.fmt.allocPrint(arena, words, .{
        version,
        marker.previous_version,
        marker.tests_not_run,
    });
}

/// This start could not open the site after a swap: the binary it replaced goes back in its
/// place, the site as it was before this release changed it, and that one runs instead, with
/// the same arguments. Returns only when there is nothing to go back to.
pub fn go_back(init: std.process.Init, db_path: []const u8, why: anyerror) void {
    std.debug.assert(db_path.len > 0);

    const arena = init.arena.allocator();
    const io = init.io;
    const marker = state_module.read_marker(io, arena, db_path) orelse return;
    const executable = std.process.executablePathAlloc(io, arena) catch return;
    const failed = std.fmt.allocPrint(arena, "{s}.failed", .{executable}) catch return;
    const cwd = std.Io.Dir.cwd();

    cwd.rename(executable, cwd, failed, io) catch return;
    // The previous binary could not come back: the new one goes back where it was, so a
    // binary is always there to start.
    cwd.rename(marker.previous_binary, cwd, executable, io) catch |err| {
        report.err("publr: the previous release could not come back ({t})", .{err});
        cwd.rename(failed, cwd, executable, io) catch |missing| {
            report.err("publr: {s} is missing; {s} holds it ({t})", .{
                executable,
                failed,
                missing,
            });
        };

        return;
    };

    const data = put_back(io, arena, db_path, marker);
    const message = std.fmt.allocPrint(arena, "{s} could not open this site ({t}); " ++
        "back on {s}{s}", .{
        marker.to,
        why,
        marker.previous_version,
        data,
    }) catch "the new release could not start";

    report.err("publr: {s}", .{message});
    state_module.remove_marker(io, arena, db_path) catch |err| {
        report.err("publr: the update's marker stays: {t}", .{err});
    };
    state_module.write(io, arena, db_path, .{
        .step = "failed",
        .target = marker.to,
        .message = message,
        .started_ms = 1,
    }) catch |err| std.log.warn("update state: {t}", .{err});

    replace(init, executable);
    // The site may be the one before this release by now: this process serves nothing.
    std.process.exit(1);
}

/// The site put back from the backup the release that failed took as it opened it, so the one
/// before finds the database it knows; how that went, for the end of a sentence. Nothing was
/// served since, so nothing is lost.
fn put_back(
    io: std.Io,
    arena: std.mem.Allocator,
    db_path: []const u8,
    marker: state_module.Marker,
) []const u8 {
    std.debug.assert(marker.to.len > 0);

    const name = restored(io, arena, db_path, marker) catch |err| {
        report.err("publr: the site could not be put back from its backup: {t}", .{err});

        return ". The site could not be put back: stop Publr and run `publr restore` with the " ++
            "newest of `publr backups`";
    };

    return if (name.len > 0) ", with the site as it was" else "";
}

/// The backup put back, by name; empty when the release took none, having changed nothing.
fn restored(
    io: std.Io,
    arena: std.mem.Allocator,
    db_path: []const u8,
    marker: state_module.Marker,
) ![]const u8 {
    std.debug.assert(db_path.len > 0);

    const stat = try std.Io.Dir.cwd().statFile(
        io,
        try state_module.marker_path(arena, db_path),
        .{},
    );
    const site = try backup.Site.of(io, arena, db_path, null);
    const entries = try backup.list(site, arena);
    const entry = taken_since(entries, marker.to, stat.mtime.toMilliseconds()) orelse return "";

    try backup.restore(site, arena, entry);

    return entry.name;
}

/// The newest backup the update to `to` took since the swap at `swapped_ms`: one from an
/// earlier try would put back a site older than the one that ran until now.
fn taken_since(entries: []const backup.Entry, to: []const u8, swapped_ms: i64) ?backup.Entry {
    std.debug.assert(to.len > 0);

    for (entries) |entry| {
        if (std.mem.eql(u8, entry.about.to, to) and entry.about.at_ms >= swapped_ms) {
            return entry;
        }
    }

    return null;
}

/// After `serve` stopped for a restart: this process becomes the binary now installed, with
/// the same arguments.
pub fn restart(init: std.process.Init, db_path: []const u8) void {
    std.debug.assert(db_path.len > 0);

    // The path names the new binary now: this process still runs the old file, renamed.
    const executable = std.process.executablePathAlloc(init.io, init.arena.allocator()) catch
        return;

    replace(init, strip_suffix(executable));
}

/// `/usr/local/bin/publr.previous` is the file this process started from; the binary at the
/// path it was started by is `/usr/local/bin/publr`.
fn strip_suffix(executable: []const u8) []const u8 {
    std.debug.assert(executable.len > 0);

    const suffix = ".previous";

    return if (std.mem.endsWith(u8, executable, suffix))
        executable[0 .. executable.len - suffix.len]
    else
        executable;
}

fn replace(init: std.process.Init, executable: []const u8) void {
    std.debug.assert(executable.len > 0);

    const arena = init.arena.allocator();
    var iterator = init.minimal.args.iterateAllocator(arena) catch return;
    var argv: std.ArrayList([]const u8) = .empty;

    _ = iterator.next();
    argv.append(arena, executable) catch return;

    while (iterator.next()) |arg| {
        argv.append(arena, arg) catch return;
    }

    const err = std.process.replace(init.io, .{
        .argv = argv.items,
    });

    report.err("publr: could not restart as {s}: {t}", .{ executable, err });
}

test "the binary a restart becomes is the one at the path this one was started by" {
    try std.testing.expectEqualStrings("/bin/publr", strip_suffix("/bin/publr.previous"));
    try std.testing.expectEqualStrings("/bin/publr", strip_suffix("/bin/publr"));
}

test "only a backup taken since the swap goes back, never an earlier try's" {
    const entries = [_]backup.Entry{
        entry_at("0.12.0", 300),
        entry_at("0.11.0", 200),
        entry_at("0.11.0", 100),
    };

    try std.testing.expectEqual(@as(i64, 200), taken_since(&entries, "0.11.0", 150).?.about.at_ms);
    try std.testing.expect(taken_since(&entries, "0.11.0", 250) == null);
    try std.testing.expect(taken_since(&.{}, "0.11.0", 1) == null);
}

fn entry_at(to: []const u8, at_ms: i64) backup.Entry {
    return .{
        .name = "backup",
        .path = "/backups/backup",
        .about = .{
            .from = "0.10.1",
            .to = to,
            .at_ms = at_ms,
            .database = "publr.db",
        },
    };
}

test "an update done without the site's tests says why they did not run" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("Updated to 0.12.0 (from 0.11.0)", try done_message(
        arena,
        "0.12.0",
        .{
            .to = "0.12.0",
            .previous_binary = "/bin/publr.previous",
            .previous_version = "0.11.0",
        },
    ));
    try std.testing.expectEqualStrings(
        "Updated to 0.12.0 (from 0.11.0). The site's tests were not run: there is no browser here",
        try done_message(arena, "0.12.0", .{
            .to = "0.12.0",
            .previous_binary = "/bin/publr.previous",
            .previous_version = "0.11.0",
            .tests_not_run = "there is no browser here",
        }),
    );
}
