//! `publr site check-copy`: this release opening a copy of a site it may take over. It runs
//! the database's migrations, starts every enabled plugin, builds every page and draws what
//! is drawn per visitor, and writes what it found (`model/site_check.zig`) for the process
//! that made the copy. Whatever it changes is thrown away with the copy.

const std = @import("std");
const server = @import("../../server.zig");
const model = @import("../../model.zig");
const report = @import("../../lib/report.zig");
const identity = @import("../../adapters/rest/identity.zig");
const refit = @import("../../operations/plugin/refit.zig");
const contracts = @import("../../operations/plugin/contracts.zig");
const store = @import("../../store.zig");
const plugin_state = @import("../../operations/plugin/state.zig");
const queue_worker = @import("../queue_worker.zig");
const routes = @import("../routes.zig");
const pages = @import("pages.zig");
const site_fits = @import("../site_fits.zig");
const plugin_refit = @import("../plugin_refit.zig");
const move = @import("../update/move.zig");
const backup = @import("../gate/backup.zig");

const check = model.site_check;
const version = @import("../../publr/version.zig").version;

pub const command = "check-copy";
/// How this process ends when the release refuses the database; stderr says why.
pub const refused_exit: u8 = 3;
const answer_bytes_max: u32 = 4 << 20;

/// Collects the problems, at most `check.problems_max` of them.
pub const Problems = struct {
    arena: std.mem.Allocator,
    list: std.ArrayList(check.Problem) = .empty,
    more: u32 = 0,

    pub fn add(problems: *Problems, problem: check.Problem) !void {
        std.debug.assert(problem.where.len > 0);
        std.debug.assert(problems.list.items.len <= check.problems_max);

        if (problems.list.items.len == check.problems_max) {
            problems.more += 1;
            return;
        }

        const arena = problems.arena;

        try problems.list.append(arena, .{
            .kind = problem.kind,
            .where = try arena.dupe(u8, problem.where),
            .file = try arena.dupe(u8, problem.file),
            .why = try arena.dupe(u8, problem.why),
            .visit = try arena.dupe(u8, problem.visit),
        });
    }
};

/// `site check-copy <answer file> [<modules folder>]`, in the copy's project folder.
///
/// `site check-copy --hosted <answer file> [--before]`, on a whole copy of a hosted site's
/// drive, where the host boots one release after the other: the release the site runs leaves
/// what it finds in the file (`--before`), and the one it would move to, with the work a
/// computer prepared laid in, answers what is new (`Report`) in its place.
pub fn run(init: std.process.Init, db_path: [:0]const u8, args: []const []const u8) !u8 {
    std.debug.assert(db_path.len > 0);

    const hosted = args.len > 1 and std.mem.eql(u8, args[0], "--hosted");
    const rest = if (hosted) args[1..] else args;

    if (rest.len == 0 or rest.len > 2) {
        report.err("publr site {s}: runs inside `publr site check`", .{command});
        return 2;
    }

    if (hosted and rest.len == 1) {
        return answer_hosted(init, db_path, rest[0]);
    }

    const modules = if (hosted or rest.len == 1) "" else rest[1];
    const found = (if (hosted)
        look_whole(init, db_path, modules)
    else
        look(init, db_path, modules)) catch |err| switch (err) {
        error.DatabaseRefused => return refused_exit,
        else => return err,
    };

    try write(init, rest[0], found);

    return 0;
}

/// `look`, with what the site's files use that this release lacks, or that a plugin it moves
/// no longer has: `site check` on a computer reads those itself, around the copy.
fn look_whole(
    init: std.process.Init,
    db_path: [:0]const u8,
    modules: []const u8,
) !check.Found {
    std.debug.assert(db_path.len > 0);

    const arena = init.arena.allocator();
    const before = try site_fits.look(init, db_path, move.apps);
    const found = try look(init, db_path, modules);
    const whole = try check.with(arena, found, try site_fits.problems(arena, before));

    if (found.plugins.len == 0) {
        return whole;
    }

    const after = try site_fits.look(init, db_path, move.apps);

    return check.with(
        arena,
        whole,
        try site_fits.dropped(arena, before.broken, after.broken, move.apps),
    );
}

/// The release the site would move to, after the one it runs looked at the same copy.
fn answer_hosted(init: std.process.Init, db_path: [:0]const u8, answer: []const u8) !u8 {
    std.debug.assert(answer.len > 0);

    const arena = init.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    // No such look (a release from before the check): everything found counts.
    const before: ?check.Found = if (cwd.readFileAlloc(
        init.io,
        answer,
        arena,
        .limited(answer_bytes_max),
    )) |text|
        // JSON at the edge: the answer file the release before wrote.
        std.json.parseFromSliceLeaky(check.Found, arena, text, .{
            .ignore_unknown_fields = true,
        }) catch |err| if (err == error.OutOfMemory) return err else null
    else |err| if (err == error.FileNotFound) null else return err;
    const work = try plugin_refit.prepared_work(init.io, arena, db_path);

    if (work) |from| {
        const site = try backup.Site.of(init.io, arena, db_path, null);

        try move.lay_apps(init.io, arena, site.project_dir, from);
    }

    const modules = if (work) |from| try std.fs.path.join(arena, &.{ from, move.plugins }) else "";
    const found = look_whole(init, db_path, modules) catch |err| switch (err) {
        error.DatabaseRefused => return refused_exit,
        else => return err,
    };

    const answered = try check.compared(arena, found, before);

    // The host hands them to the site it moves: its start there downloads nothing.
    try keep_modules(init, db_path, answered.plugins);
    try write(init, answer, answered);

    return 0;
}

/// The modules of the plugins this release moves, where its first start looks for them
/// (`plugin_refit.prepared_dir`).
fn keep_modules(
    init: std.process.Init,
    db_path: []const u8,
    moved: []const check.Moved,
) !void {
    std.debug.assert(db_path.len > 0);

    const arena = init.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const kept = try plugin_refit.prepared_dir(arena, db_path, version);
    const data = std.fs.path.dirname(db_path) orelse ".";

    try cwd.deleteTree(init.io, std.fs.path.dirname(kept).?);

    if (moved.len == 0) {
        return;
    }

    try cwd.createDirPath(init.io, kept);

    for (moved) |one| {
        const from = try std.fmt.allocPrint(arena, "{s}/plugins/{s}.wasm", .{ data, one.hash });
        const to = try std.fmt.allocPrint(arena, "{s}/{s}.wasm", .{ kept, one.name });

        try cwd.copyFile(from, cwd, to, init.io, .{});
    }
}

fn write(init: std.process.Init, path: []const u8, value: anytype) !void {
    std.debug.assert(path.len > 0);

    // JSON at the edge: the answer file one release writes and another may read.
    const text = try std.json.Stringify.valueAlloc(init.arena.allocator(), value, .{});

    try std.Io.Dir.cwd().writeFile(init.io, .{
        .sub_path = path,
        .data = text,
    });
}

/// `modules`: plugins built for this release, taken before the marketplace's; empty for none.
fn look(init: std.process.Init, db_path: [:0]const u8, modules: []const u8) !check.Found {
    std.debug.assert(db_path.len > 0);

    const arena = init.arena.allocator();
    var application: server.Server = undefined;

    // A refusal says why on stderr and ends this process: the one waiting reads it there.
    try application.init_with(init, db_path, .{
        .backup = false,
    });
    defer application.deinit();

    var project = project_of(init, &application, db_path);

    project.outside = try queue_worker.outside_of(arena, &.{});

    var problems: Problems = .{
        .arena = arena,
    };
    const moved = try bring_plugins(init, &application, &project, modules, &problems);
    const ran = try start_plugins(&application, &project, &problems);
    const drawn = try pages.check(init, &application, &project, &problems);

    return .{
        .publr = version,
        .problems = problems.list.items,
        .more = problems.more,
        .plugins = moved,
        .plugins_checked = ran,
        .pages_checked = drawn,
    };
}

fn project_of(
    init: std.process.Init,
    application: *server.Server,
    db_path: []const u8,
) routes.Project {
    std.debug.assert(db_path.len > 0);
    std.debug.assert(application.runtime.open_count == 1);

    return .{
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
        // Nothing a copy does reaches the site's people.
        .on_copy = true,
    };
}

/// The plugins this release does not run moved to versions it does, as it would bring them
/// along; the rest named.
fn bring_plugins(
    init: std.process.Init,
    application: *server.Server,
    project: *routes.Project,
    modules: []const u8,
    problems: *Problems,
) ![]const check.Moved {
    std.debug.assert(project.on_copy);

    if (application.sandboxed_plugins.not_loaded.items.len == 0 and modules.len == 0) {
        return &.{};
    }

    const arena = init.arena.allocator();
    var ctx = identity.context(project, arena, .system);

    // Work of its own, as a queued run is: it may ask the marketplace.
    ctx.job = "plugin_refit";

    const found = try refit.run(&ctx, .{
        .folder = modules,
    });
    const moved = try arena.alloc(check.Moved, found.moved.len);

    for (found.moved, moved) |one, *shown| {
        shown.* = .{
            .name = one.name,
            .from = one.from,
            .to = one.to,
            .hash = one.hash,
            .asks = one.asks,
        };
    }

    for (found.unfit) |one| {
        try problems.add(.{
            .kind = .plugin,
            .where = one.name,
            .why = one.why,
        });
    }

    try application.sandboxed_plugins.load_all(&application.connection);

    return moved;
}

/// Every enabled plugin's module really started: one that loads by its name's word only
/// fails at its first call, in front of a visitor.
fn start_plugins(
    application: *server.Server,
    project: *routes.Project,
    problems: *Problems,
) !u32 {
    std.debug.assert(project.connection.transaction_depth == 0);

    const host = &application.sandboxed_plugins;

    for (host.loaded.items) |*loaded| {
        // Dropped error: named as the plugin's problem; the sandbox said more on stderr.
        _ = loaded.ensure_instance() catch |err| {
            const name = loaded.manifest.name;
            const why = try std.fmt.allocPrint(problems.arena, "It does not start: {t}.", .{err});

            try problems.add(.{
                .kind = .plugin,
                .where = name,
                .why = why,
            });
        };
        host.drop_idle();
    }

    for (host.not_loaded.items) |one| {
        if (!named(problems, one.name)) {
            try problems.add(.{
                .kind = .plugin,
                .where = one.name,
                .why = one.why,
            });
        }
    }

    try stand_together(project, problems);

    return @intCast(host.loaded.items.len);
}

/// What each enabled plugin needs of the others, as they are now.
fn stand_together(project: *routes.Project, problems: *Problems) !void {
    std.debug.assert(project.connection.transaction_depth == 0);

    var ctx = identity.context(project, problems.arena, .system);
    const there = try contracts.providers(&ctx, .{});

    for (try store.sandboxed_plugins.list(ctx.db, ctx.arena)) |row| {
        if (!row.enabled or named(problems, row.name)) {
            continue;
        }

        const decoded = try plugin_state.decode(ctx.arena, row);
        const standing = try contracts.standing_among(&ctx, &decoded.manifest, there);

        if (standing.blocked.len > 0) {
            try problems.add(.{
                .kind = .plugin,
                .where = row.name,
                .why = try std.mem.join(ctx.arena, " ", standing.blocked),
            });
        }
    }
}

fn named(problems: *const Problems, plugin: []const u8) bool {
    std.debug.assert(plugin.len > 0);

    for (problems.list.items) |problem| {
        if (problem.kind == .plugin and std.mem.eql(u8, problem.where, plugin)) {
            return true;
        }
    }

    return false;
}
