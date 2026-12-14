//! `publr pages-run`: the builder `serve` starts beside itself while pages wait
//! (`apps/waiting.zig`), so no page is built in the server's request loop. It loads the apps
//! as `serve` does, writes every page whose file is missing (`apps/fill.zig`), each pass one
//! run of background work in the admin's notifications, and ends once the folder is whole;
//! `serve` starts it again when a change drops more. It ends with `serve`, and when the apps
//! or the installed plugins change under it, so the next one draws with what `serve` has.
const std = @import("std");
const report = @import("../lib/report.zig");
const server = @import("../server.zig");
const store = @import("../store.zig");
const spawn = @import("../lib/spawn.zig");
const apps_adapter = @import("../adapters/apps.zig");
const apps_host = @import("apps_host.zig");
const apps_watch = @import("apps_watch.zig");
const build_command = @import("build.zig");
const queue_worker = @import("queue_worker.zig");
const routes = @import("routes.zig");
const db = @import("../lib/db.zig");
const hold = @import("../lib/hold.zig");
const sdk = @import("../sdk.zig");

const fill = apps_adapter.fill;
const waiting = apps_adapter.waiting;

pub const command = "pages-run";

/// Passes one builder makes before it ends and `serve` starts another: a bound, never
/// reached while changes leave it time to finish.
const passes_max: u32 = 1000;

/// How often the apps folder and the plugins are looked at while pages are written.
const look_every_ms: i64 = 1000;

pub fn run(init: std.process.Init, db_path: [:0]const u8, args: []const []const u8) !u8 {
    std.debug.assert(db_path.len > 0);
    std.debug.assert(passes_max > 0);

    queue_worker.default_signals();

    const flags = build_command.parse_flags(args);

    if (flags.exit) |code| {
        return code;
    }

    var application: server.Server = undefined;
    try application.init(init, db_path);
    defer application.deinit();

    var project: routes.Project = .{
        .connection = &application.connection,
        .auth = &application.auth,
        .io = init.io,
        .sandboxed_plugins = application.sandboxed(),
        .plugin_states = &application.plugin_states,
        .files = application.files_of(),
        .scratch = &application.scratch,
        .call_scratch = &application.call_scratch,
        .plugin_memory = &application.plugin_memory,
        .definitions = &application.definitions,
        .languages = &application.languages,
    };

    try project.name_cookies(init.arena.allocator());

    var host: apps_host.AppsHost = .{
        .gpa = init.gpa,
        .index = &application.index,
        .project = &project,
        .mode = .{
            .options = flags.options,
            .serves = false,
        },
    };

    host.start();
    defer host.close();

    if (project.apps_failed) {
        return 1;
    }

    open_outputs(&project);

    var watched: Watched = .{
        .io = init.io,
        .connection = &application.connection,
        .parent = std.posix.getppid(),
        .latch = application.latched(),
        .dir = host.dir,
        .apps = host.stamp,
        .plugins = try store.sandboxed_plugins.stamp(&application.connection),
    };

    for (0..passes_max) |_| {
        if (!waiting.waits(&application.connection)) {
            return 0;
        }

        const stop: fill.Stop = .{
            .context = &watched,
            .asked = Watched.asked,
        };
        const done = try fill.pass(&project, init.gpa, stop);

        if (done.total > 0) {
            report.info("publr: built {d} of {d} pages in the background ({d} failed)\n", .{
                done.written,
                done.total,
                done.failed,
            });
        }

        if (done.stopped) {
            return 0;
        }
    }

    return 0;
}

/// Each app's folder as `serve` keeps it, only where it was built by these templates: an
/// app whose folder `serve` has not built again yet is left to it.
fn open_outputs(project: *const routes.Project) void {
    std.debug.assert(project.apps.len <= apps_adapter.spec.apps_max);

    for (project.apps) |*app| {
        if (app.program == null or app.options.on_demand) {
            continue;
        }

        app.open_existing_output();

        if (app.output != null and !apps_adapter.markers.current(app)) {
            app.output.?.close(app.io);
            app.output = null;
        }
    }
}

/// What ends a pass early: `serve` ended, the site is to be held, or the apps or the plugins
/// changed under it.
const Watched = struct {
    io: std.Io,
    connection: *db.Db,
    parent: std.posix.pid_t,
    latch: ?*hold.Latch,
    dir: []const u8,
    apps: u64,
    plugins: store.sandboxed_plugins.Stamp,
    looked_ms: i64 = 0,

    fn asked(context: *anyopaque) ?[]const u8 {
        const watched: *Watched = @ptrCast(@alignCast(context));

        std.debug.assert(watched.parent > 0);

        // Orphaned, a process is handed to another parent: `serve` has ended.
        if (std.posix.getppid() != watched.parent) {
            return "stopped: the server stopped";
        }

        if (watched.latch) |latch| {
            if (latch.asked()) {
                return "stopped: the site is about to be held; the next run builds the rest";
            }
        }

        const now_ms = sdk.context.wall_clock_ms(watched.io);

        if (now_ms - watched.looked_ms < look_every_ms) {
            return null;
        }

        watched.looked_ms = now_ms;

        if (watched.dir.len > 0 and apps_watch.stamp_of(watched.io, watched.dir) != watched.apps) {
            return "stopped: the templates changed; the next run builds the rest";
        }

        // Dropped error: plugins that cannot be read are taken as unchanged.
        const plugins = store.sandboxed_plugins.stamp(watched.connection) catch return null;

        if (!std.meta.eql(plugins, watched.plugins)) {
            return "stopped: the plugins changed; the next run builds the rest";
        }

        return null;
    }
};

/// The builder `serve` starts while pages wait and no builder runs, at most once a second,
/// started with `posix_spawn` as the queue worker is (`queue_worker.Keeper`).
pub const Builder = struct {
    /// `publr --db <path> pages-run --out <dir> --url <base> --apps <dir>`, as C strings.
    argv: [*:null]const ?[*:0]const u8,
    pid: ?std.c.pid_t = null,
    next_look_ms: i64 = 0,
    /// Whether runs a builder left running as it ended (stopped with `serve`, or crashed)
    /// were ended as stopped: at the first tick, and after each builder.
    swept: bool = false,

    pub fn tick(builder: *Builder, connection: *db.Db, now_ms: i64) void {
        std.debug.assert(builder.argv[0] != null);
        std.debug.assert(now_ms >= 0);

        if (now_ms < builder.next_look_ms) {
            return;
        }

        builder.next_look_ms = now_ms + 500;

        if (builder.pid) |pid| {
            if (!spawn.ended(pid)) {
                return;
            }

            builder.pid = null;
            builder.swept = false;
            // Ended: a builder that keeps failing is started no more than every 2 s.
            builder.next_look_ms = now_ms + 2000;

            return;
        }

        if (!builder.swept) {
            builder.swept = true;
            // Dropped error: a run left showing as running until the next sweep.
            _ = store.background_work.stop_left(connection, fill.label, now_ms) catch 0;
        }

        if (!waiting.waits(connection)) {
            return;
        }

        // Dropped error: said; the next look starts it again.
        builder.pid = spawn.start(builder.argv) catch |err| blk: {
            std.log.warn("pages: the background build did not start: {t}", .{err});
            break :blk null;
        };
    }

    pub fn stop(builder: *Builder) void {
        std.debug.assert(builder.argv[0] != null);

        if (builder.pid) |pid| {
            spawn.stop(pid);
        }

        builder.pid = null;
    }
};

/// How `serve` starts the builder: on its database, with the folders and the address its
/// apps are served with.
pub fn argv_of(
    arena: std.mem.Allocator,
    executable: []const u8,
    db_path: []const u8,
    options: apps_adapter.Options,
) error{OutOfMemory}![:null]?[*:0]const u8 {
    std.debug.assert(executable.len > 0);
    std.debug.assert(db_path.len > 0);

    const words = [_][]const u8{
        executable,
        "--db",
        db_path,
        command,
        "--out",
        options.output_dir,
        "--url",
        options.base_url,
        "--apps",
        options.apps_dir,
    };
    const argv = try arena.allocSentinel(?[*:0]const u8, words.len, null);

    for (words, argv) |word, *slot| {
        slot.* = try arena.dupeSentinel(u8, word, 0);
    }

    return argv;
}
