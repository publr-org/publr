//! The shop's verbs past `make`: `load` (a catalog into a new site, on a branch), `walk`
//! (that site, every page and list), `check` (make, load and walk, compared with the last
//! run: what a release runs), `export` (the catalog as an old shop's CSV) and `serve` (its
//! images over HTTP, for an agent to download).
const std = @import("std");
const command = @import("command.zig");
const steps = @import("steps.zig");
const load = @import("load.zig");
const walk = @import("walk.zig");
const shop_export = @import("export.zig");

pub const usage =
    \\       shop-size check --work <folder> --command <publr command> --publr <publr>
    \\                       [--catalog <folder>] [--previous <results.json>]
    \\       shop-size load  --work <folder> --catalog <folder> --command <c> --publr <p>
    \\                       [--branch <name>]
    \\       shop-size walk  --work <folder> --command <c> --publr <p> [--branch <name>]
    \\       shop-size export --catalog <folder> --out <folder> --address <http://host:port>
    \\       shop-size serve --folder <folder> --port <n> [--host 127.0.0.1]
    \\       shop-size score --transcript <agent's transcript> [--counts <site's counts.json>]
    \\
;

/// The folder `check` and `load` make their site in says so, so a later run may empty it.
const marker = ".shop-size-work";
const site_name = "shop-size-check";
const default_branch = "catalog-load";

const Flags = struct {
    work: []const u8 = "",
    catalog: []const u8 = "",
    command: []const u8 = "",
    publr: []const u8 = "",
    branch: ?[]const u8 = null,
    previous: ?[]const u8 = null,
    transcript: []const u8 = "",
    counts: []const u8 = "",
    out: []const u8 = "",
    address: []const u8 = "",
    folder: []const u8 = "",
    port: u16 = 0,
    host: []const u8 = "127.0.0.1",
};

pub const Make = fn (init: std.process.Init, out: []const u8) anyerror!void;

pub fn main(init: std.process.Init, words: []const []const u8, make: *const Make) !u8 {
    std.debug.assert(words.len > 0);
    std.debug.assert(words.len < 64);

    const verb = words[0];
    const flags = parse(words[1..]) orelse {
        std.debug.print("usage: shop-size make ...\n{s}", .{usage});
        return 2;
    };

    if (std.mem.eql(u8, verb, "export")) {
        return shop_export.write(init, flags.catalog, flags.out, flags.address);
    }

    if (std.mem.eql(u8, verb, "score")) {
        return @import("score.zig").run(init, flags.transcript, flags.counts);
    }

    if (std.mem.eql(u8, verb, "serve")) {
        return @import("files_server.zig").serve(init, flags.folder, flags.host, flags.port);
    }

    if (flags.work.len == 0 or flags.command.len == 0 or flags.publr.len == 0) {
        std.debug.print("{s}", .{usage});
        return 2;
    }

    if (std.mem.eql(u8, verb, "check")) {
        return check(init, flags, make);
    }

    if (std.mem.eql(u8, verb, "load")) {
        var prepared_flags = flags;

        prepared_flags.work = try std.Io.Dir.cwd().realPathFileAlloc(
            init.io,
            try prepared(init, flags),
            init.arena.allocator(),
        );

        return run_load(init, prepared_flags, false);
    }

    if (std.mem.eql(u8, verb, "walk")) {
        return run_walk(init, flags);
    }

    std.debug.print("{s}", .{usage});

    return 2;
}

fn parse(given: []const []const u8) ?Flags {
    std.debug.assert(given.len < 64);

    var flags: Flags = .{};
    var index: u32 = 0;

    while (index + 1 < given.len) : (index += 2) {
        const flag = given[index];
        const value = given[index + 1];

        if (!take(&flags, flag, value)) {
            return null;
        }
    }

    std.debug.assert(index <= given.len);

    return if (index == given.len) flags else null;
}

/// `--<field> <value>` kept in the field of that name; false for a flag `Flags` has not, or a
/// port that is no number.
fn take(flags: *Flags, flag: []const u8, value: []const u8) bool {
    std.debug.assert(value.len < 1 << 16);
    std.debug.assert(flag.len < 64);

    const shape = @typeInfo(Flags).@"struct";

    inline for (shape.field_names, shape.field_types) |name, kind| {
        if (std.mem.eql(u8, flag, "--" ++ name)) {
            @field(flags, name) = switch (kind) {
                u16 => std.fmt.parseInt(u16, value, 10) catch return false,
                else => value,
            };

            return true;
        }
    }

    return false;
}

/// Make (unless `--catalog` names one), load onto a branch, walk; results in
/// `<work>/results.json`, set beside `--previous`. Exit 1 when a step failed.
fn check(init: std.process.Init, given: Flags, make: *const Make) !u8 {
    std.debug.assert(given.work.len > 0);
    std.debug.assert(given.command.len > 0);

    var flags = given;
    const arena = init.arena.allocator();
    const work = try std.Io.Dir.cwd().realPathFileAlloc(init.io, try prepared(init, flags), arena);

    flags.work = work;

    if (flags.branch == null) {
        flags.branch = default_branch;
    }

    if (flags.catalog.len == 0) {
        flags.catalog = try std.fs.path.join(arena, &.{ work, "catalog" });
        std.debug.print("making the catalog in {s}\n", .{flags.catalog});
        try make(init, flags.catalog);
    }

    return run_load(init, flags, true);
}

/// The work folder, emptied of an earlier run (its site stopped first), or made; one that
/// holds anything else is refused.
fn prepared(init: std.process.Init, flags: Flags) ![]const u8 {
    std.debug.assert(flags.work.len > 0);
    std.debug.assert(marker.len > 0);

    const cwd = std.Io.Dir.cwd();
    const arena = init.arena.allocator();

    try cwd.createDirPath(init.io, flags.work);

    var dir = try cwd.openDir(init.io, flags.work, .{
        .iterate = true,
    });
    defer dir.close(init.io);

    if (dir.access(init.io, marker, .{})) {
        var site = try site_of(init, flags);

        site.folder = try std.fs.path.join(arena, &.{ flags.work, "sites", site_name });
        stop(site);

        for ([_][]const u8{ "sites", "config", "seed" }) |name| {
            try dir.deleteTree(init.io, name);
        }
    } else |_| {
        var entries = dir.iterate();

        if (try entries.next(init.io) != null) {
            std.debug.print("{s} holds files of its own; give an empty or new folder\n", .{
                flags.work,
            });
            return error.WorkNotEmpty;
        }

        try dir.writeFile(init.io, .{
            .sub_path = marker,
            .data = "made by zig build shop-size; emptied by its next run\n",
        });
    }

    return flags.work;
}

fn site_of(init: std.process.Init, flags: Flags) !command.Site {
    std.debug.assert(flags.work.len > 0);
    std.debug.assert(flags.command.len > 0);

    const arena = init.arena.allocator();
    const config = try std.fs.path.join(arena, &.{ flags.work, "config" });
    const environ = try arena.create(std.process.Environ.Map);

    environ.* = try command.environ_of(arena, init.environ_map, config);

    return .{
        .io = init.io,
        .arena = arena,
        .command = flags.command,
        .publr = flags.publr,
        .folder = flags.work,
        .environ = environ,
    };
}

fn run_load(init: std.process.Init, flags: Flags, then_walk: bool) !u8 {
    std.debug.assert(flags.work.len > 0);
    std.debug.assert(flags.catalog.len > 0);

    const arena = init.arena.allocator();
    var run: steps.Run = .{
        .io = init.io,
        .arena = arena,
        .site = try site_of(init, flags),
    };
    var failures: walk.Failures = .empty;

    _ = load.load(&run, .{
        .catalog = flags.catalog,
        .work = flags.work,
        .name = site_name,
        .branch = flags.branch,
    }) catch |err| switch (err) {
        error.StepFailed => {
            if (run.open != null) {
                _ = try run.end();
            }

            try failures.append(arena, run.list.getLast().failed);
        },
        else => |other| return other,
    };

    if (then_walk and failures.items.len == 0) {
        try walk.walk(&run, &failures);
    }

    const code = try finish(init, &run, flags, failures.items);

    run.site.branch = null;
    stop(run.site);

    return code;
}

fn run_walk(init: std.process.Init, flags: Flags) !u8 {
    std.debug.assert(flags.work.len > 0);
    std.debug.assert(flags.command.len > 0);

    const arena = init.arena.allocator();
    var site = try site_of(init, flags);

    site.folder = try std.fs.path.join(arena, &.{ flags.work, "sites", site_name });

    // `start` is the site's own command: it takes no branch. The branch is served once open.
    const branch = flags.branch orelse default_branch;
    const started = try command.run(site, &.{ "start", site_name });
    const opened = try command.run(site, &.{ "branch", "open", "--name", branch });

    site.branch = branch;

    var run: steps.Run = .{
        .io = init.io,
        .arena = arena,
        .site = site,
    };
    var failures: walk.Failures = .empty;

    for ([_]command.Answer{ started, opened }) |answer| {
        if (answer.code != 0) {
            std.debug.print("publr start {s}: {s}{s}\n", .{
                site_name,
                answer.stdout,
                answer.stderr,
            });
            return 1;
        }
    }

    try walk.walk(&run, &failures);

    return finish(init, &run, flags, failures.items);
}

/// The site's servers stopped, the branch's first: by name, never `--all`.
fn stop(site: command.Site) void {
    std.debug.assert(site.folder.len > 0);
    std.debug.assert(site.branch == null);

    var dir = std.Io.Dir.cwd().openDir(site.io, site.folder, .{}) catch return;
    dir.close(site.io);

    const words = [_][]const []const u8{
        &.{ "branch", "stop", "--name", default_branch },
        &.{ "stop", site_name },
    };

    for (words) |one| {
        const answer = command.run(site, one) catch |err| {
            std.debug.print("publr {s}: {t}\n", .{ one[0], err });
            continue;
        };

        if (answer.code != 0) {
            std.debug.print("publr {s}: {s}{s}\n", .{ one[0], answer.stdout, answer.stderr });
        }
    }
}

fn finish(
    init: std.process.Init,
    run: *steps.Run,
    flags: Flags,
    failures: []const []const u8,
) !u8 {
    std.debug.assert(flags.work.len > 0);
    std.debug.assert(run.open == null);

    const arena = init.arena.allocator();
    const version = try command.run_argv(run.site, &.{ flags.publr, "--version" }, flags.work);
    const said = std.mem.trim(u8, version.stdout, " \n");
    const results = try std.fs.path.join(arena, &.{ flags.work, "results.json" });

    try steps.write(init.io, arena, results, .{
        .publr = if (std.mem.startsWith(u8, said, "publr ")) said[6..] else said,
        .steps = run.list.items,
    }, flags.previous);
    std.debug.print("\nresults in {s}\n", .{results});

    for (failures) |failure| {
        std.debug.print("FAILED {s}\n", .{failure});
    }

    std.debug.print("{d} steps, {d} failed\n", .{ run.list.items.len, failures.len });

    return if (failures.len == 0) 0 else 1;
}
