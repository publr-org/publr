//! `publr site check`: whether this site can move to this Publr, and what it would break.
//! Run by the release the site would move to: it copies the site, opens the copy
//! (`site_check/opened.zig`, a process of its own, so a release that hangs or crashes is an
//! answer too), and, when the release the site runs is named, leaves out what is broken
//! there already. The site itself is only read. Publr's own updater, Publr Cloud, the
//! `publr` command and Desktop all ask this before they move a site.

const std = @import("std");
const db = @import("../lib/db.zig");
const report = @import("../lib/report.zig");
const model = @import("../model.zig");
const gate = @import("gate.zig");
const server = @import("../server.zig");
const settings = @import("../store/settings.zig");
const opened = @import("site_check/opened.zig");
const earlier_release = @import("site_check/earlier.zig");
const site_fits = @import("site_fits.zig");
const pages_compared = @import("site_check/pages_compared.zig");
const asked = @import("site_check/asked.zig");
const compare = @import("../site_tests/compare.zig");
const report_page = @import("../site_tests/report.zig");
const plugin_refit = @import("plugin_refit.zig");
const move = @import("update/move.zig");

const check = model.site_check;
const version = @import("../publr/version.zig").version;

/// How long a release may take to open the copy and draw every page.
const limit_s: i64 = 10 * 60;
const answer_bytes_max: u32 = 4 << 20;
const said_bytes_max: u32 = 4 << 20;
/// Copies of the site a project makes of itself: checked on their own, never with it.
const without = [_][]const u8{ "environments", "branches" };

pub const help =
    \\Usage: publr [--db <path>] site check [--against <publr>] [--with <folder>] [--json]
    \\                                    [--prepare] [--pages] [--report]
    \\
    \\Whether this site can move to this Publr. First, at once, whether this release has
    \\everything the site uses (`publr site fits`); then the site is copied, the copy opened
    \\with this release, every plugin started and every page built. The site is only read.
    \\Exits 0 when it can move, 1 when something stops it.
    \\
    \\  --against <publr>  The release the site runs now, a path: what is broken on it too is
    \\                     listed apart, and stops nothing
    \\  --with <folder>    Work prepared for this release, tried with it: its `apps/` in place of
    \\                     the site's, its `plugins/<name>.wasm` in place of those installed
    \\  --prepare          Keep the plugin versions this release needs beside the site, for the
    \\                     start that moves it
    \\  --pages            With --against, when nothing stops it: every page on both releases
    \\                     in a browser, what differs named (at most 40 pages)
    \\  --report           The same, both pictures of every page opened in your browser
    \\  --json             The answer as JSON
    \\  -h, --help         Print this help
    \\
;

const Flags = struct {
    against: []const u8 = "",
    with: []const u8 = "",
    json: bool = false,
    prepare: bool = false,
    pages: bool = false,
    report: bool = false,
    help: bool = false,
};

pub fn handles(args: []const []const u8) bool {
    std.debug.assert(args.len > 0);

    return args.len > 1 and std.mem.eql(u8, args[0], "site") and
        (std.mem.eql(u8, args[1], "check") or std.mem.eql(u8, args[1], opened.command));
}

pub fn run(
    init: std.process.Init,
    out: *std.Io.Writer,
    db_path: [:0]const u8,
    args: []const []const u8,
) !u8 {
    std.debug.assert(handles(args));
    std.debug.assert(db_path.len > 0);

    if (std.mem.eql(u8, args[1], opened.command)) {
        return opened.run(init, db_path, args[2..]);
    }

    const flags = flags_of(args[2..]) orelse {
        report.err("publr site check: unknown arguments", .{});
        try out.writeAll(help);
        return 2;
    };

    if (flags.help) {
        try out.writeAll(help);
        return 0;
    }

    if (!server.exists(init.io, db_path)) {
        report.err("publr site check: no site here ({s})", .{db_path});
        return 2;
    }

    if (flags.pages and flags.against.len == 0) {
        report.err("publr site check: --pages needs the release the site runs (--against)", .{});
        return 2;
    }

    const found = try checked(init, db_path, flags);
    var answer = found.answer;

    if (flags.report) {
        answer.report = try page_of(init, db_path, found);

        if (answer.pages) |*pages| {
            pages.report = answer.report;
        }
    }

    // With `--json` whoever asked opens it: it may ask more than once.
    defer if (!flags.json and answer.report.len > 0) report_page.open(init, answer.report);

    if (flags.json) {
        // JSON at the edge: what `--json` prints.
        try std.json.Stringify.value(answer, .{}, out);
        try out.writeAll("\n");
    } else {
        try write(out, answer);
    }

    return @intFromBool(!answer.ok);
}

fn flags_of(args: []const []const u8) ?Flags {
    var flags: Flags = .{};
    var index: u32 = 0;

    std.debug.assert(args.len <= 128);

    while (index < args.len) : (index += 1) {
        const arg = args[index];

        if (std.mem.eql(u8, arg, "--json")) {
            flags.json = true;
        } else if (std.mem.eql(u8, arg, "--prepare")) {
            flags.prepare = true;
        } else if (std.mem.eql(u8, arg, "--pages")) {
            flags.pages = true;
        } else if (std.mem.eql(u8, arg, "--report")) {
            flags.pages = true;
            flags.report = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            flags.help = true;
        } else if (std.mem.eql(u8, arg, "--against") and index + 1 < args.len) {
            index += 1;
            flags.against = args[index];
        } else if (std.mem.eql(u8, arg, "--with") and index + 1 < args.len) {
            index += 1;
            flags.with = args[index];
        } else {
            return null;
        }
    }

    return flags;
}

/// What each check found: the report's page shows them one after the other.
const Found = struct {
    /// The whole answer.
    answer: check.Report,
    /// The first check alone: what the site uses against what this release has.
    fits: check.Report,
    /// The second: the copy opened, before its pages were compared; null when the first
    /// stopped the move.
    copy: ?check.Report = null,
    /// Every page on both releases, when they were looked at.
    pages: ?compare.Answer = null,
};

/// What the site's files name against what this release has, at once; only a site it has
/// everything for is worth a copy.
fn checked(init: std.process.Init, db_path: [:0]const u8, flags: Flags) !Found {
    std.debug.assert(db_path.len > 0);

    const arena = init.arena.allocator();
    const own = try std.fs.path.join(arena, &.{ flags.with, move.apps });
    const prepared = flags.with.len > 0 and server.exists(init.io, own);
    const fits = try site_fits.look(init, db_path, if (prepared) own else "apps");
    var first: check.Report = .{
        .publr = version,
        .ok = true,
        .problems = &.{},
    };

    if (!fits.ok) {
        first = try check.compared(arena, .{
            .publr = version,
            .problems = try site_fits.problems(arena, fits),
            .more = fits.more,
        }, try earlier_fits(init, db_path, flags.against));
    }

    first.leaving = fits.leaving;

    if (!first.ok) {
        return .{
            .answer = first,
            .fits = first,
        };
    }

    var found = try checked_copy(init, db_path, flags, fits.broken, first);

    found.answer.leaving = fits.leaving;

    return found;
}

/// The page of `--report`: what each check found, then every page on both releases when they
/// were looked at. Beside the pictures of the pages; answers its whole path.
fn page_of(init: std.process.Init, db_path: [:0]const u8, found: Found) ![]const u8 {
    std.debug.assert(db_path.len > 0);

    const arena = init.arena.allocator();
    const answer = found.answer;
    const site = try gate.backup.Site.of(init.io, arena, db_path, null);
    const dir = try std.fs.path.join(arena, &.{ site.data_dir, "updates", "compared", "pages" });
    const Seen = struct {
        ok: bool,
        problems: []const check.Problem,
        already: []const check.Problem,
        more: u32,
        plugins: []const check.Moved = &.{},
        plugins_checked: u32 = 0,
        pages_checked: u32 = 0,
    };
    const copy: ?Seen = if (found.copy) |opened_copy| .{
        .ok = opened_copy.ok,
        .problems = opened_copy.problems,
        .already = opened_copy.already,
        .more = opened_copy.more,
        .plugins = opened_copy.plugins,
        .plugins_checked = opened_copy.plugins_checked,
        .pages_checked = opened_copy.pages_checked,
    } else null;
    // JSON at the edge: what the report's page reads.
    const checks = try std.json.Stringify.valueAlloc(arena, .{
        .publr = answer.publr,
        .against = answer.against,
        .ok = answer.ok,
        .prompt = answer.prompt,
        .fits = .{
            .ok = found.fits.ok,
            .problems = found.fits.problems,
            .already = found.fits.already,
            .more = found.fits.more,
            .leaving = found.fits.leaving,
        },
        .copy = copy,
    }, .{});

    if (found.pages) |pages| {
        if (pages.sides) |sides| {
            return report_page.write(init, dir, sides.after, pages.reports, &.{}, sides, checks);
        }
    }

    // Pictures of an earlier look are not this one's.
    try std.Io.Dir.cwd().deleteTree(init.io, dir);

    return report_page.write(init, dir, answer.publr, &.{}, &.{}, .{
        .before = if (answer.against.len > 0)
            try std.fmt.allocPrint(arena, "Publr {s}", .{answer.against})
        else
            "The Publr it runs",
        .after = "Publr " ++ version,
    }, checks);
}

/// What the release the site runs lacks of it already: a name no release had stops nothing.
/// Null when that release cannot say (one before 0.11).
fn earlier_fits(
    init: std.process.Init,
    db_path: [:0]const u8,
    against: []const u8,
) !?check.Found {
    std.debug.assert(db_path.len > 0);

    if (against.len == 0) {
        return null;
    }

    const arena = init.arena.allocator();
    const ended = try std.process.run(arena, init.io, .{
        .argv = &.{ against, "--db", db_path, "site", site_fits.command, "--json" },
        .stdout_limit = .limited(answer_bytes_max),
        .stderr_limit = .limited(said_bytes_max),
    });

    // JSON at the edge: what another release's `site fits --json` prints.
    const answer = std.json.parseFromSliceLeaky(
        model.site_fits.Report,
        arena,
        ended.stdout,
        .{
            .ignore_unknown_fields = true,
        },
        // Dropped error: a release with no such command prints its usage.
    ) catch |err| return if (err == error.OutOfMemory) err else null;

    return .{
        .publr = answer.publr,
        .problems = try site_fits.problems(arena, answer),
        .more = answer.more,
    };
}

/// `found` with what the plugins moved along no longer have and the site's files ask for;
/// `before` is what they lacked as the site has them now.
fn with_moved_plugins(
    here: Copy,
    found: check.Found,
    before: []const model.site_fits.Item,
) !check.Found {
    std.debug.assert(found.problems.len <= check.problems_max);

    const arena = here.init.arena.allocator();
    const apps = try std.fs.path.join(arena, &.{ here.folder, move.apps });
    const database = try arena.dupeSentinel(u8, here.database, 0);
    const after = try site_fits.look(here.init, database, apps);

    return check.with(arena, found, try site_fits.dropped(arena, before, after.broken, apps));
}

/// The site copied, the copy opened by each release, and the copy removed.
fn checked_copy(
    init: std.process.Init,
    db_path: [:0]const u8,
    flags: Flags,
    broken: []const model.site_fits.Item,
    /// What the first check found.
    first: check.Report,
) !Found {
    std.debug.assert(db_path.len > 0);

    const arena = init.arena.allocator();
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    var site = try gate.backup.Site.of(io, arena, db_path, null);

    site.without = &without;

    const updates = try std.fs.path.join(arena, &.{ site.data_dir, "updates" });
    const root = try std.fmt.allocPrint(arena, "{s}/check-{d}", .{ updates, std.c.getpid() });

    try cwd.deleteTree(io, root);
    // Dropped error: a copy left behind is said; a later check of this site removes nothing of
    // it, and it holds nothing the site lacks.
    defer cwd.deleteTree(io, root) catch |err| {
        std.log.warn("removing the copy {s}: {t}", .{ root, err });
    };

    try copy_site(site, arena, db_path, root);

    const here: Copy = .{
        .init = init,
        .root = root,
        .database = try std.fs.path.join(arena, &.{ root, "data", site.database }),
        .folder = try folder_of(arena, io, root),
    };
    // The release the site runs first, while the copy is as that release left the site.
    const looked = if (flags.against.len > 0) try here.before(flags.against) else null;
    var before = if (looked) |earlier| earlier.found else null;

    var prepared = here;

    if (flags.with.len > 0) {
        const with = try cwd.realPathFileAlloc(io, flags.with, arena);
        const modules = try std.fs.path.join(arena, &.{ with, move.plugins });

        try move.lay_apps(io, arena, here.folder, with);
        prepared.modules = if (server.exists(io, modules)) modules else "";
    }

    const binary = try std.process.executablePathAlloc(io, arena);
    const opened_copy = (try prepared.open(binary, version)).?;
    const found = if (opened_copy.plugins.len > 0)
        try with_moved_plugins(prepared, opened_copy, broken)
    else
        opened_copy;

    // A release before 0.11 drew no page for the check: the ones this one cannot draw are
    // asked of it as a visitor would.
    if (looked) |earlier| {
        if (!earlier.pages) {
            before = try check.with(arena, earlier.found, try here.asked_of(
                site,
                db_path,
                flags.against,
                earlier.found.publr,
                found.problems,
            ));
        }
    }

    var answer = try check.compared(arena, found, before);
    const copied = answer;
    var pages_found: ?compare.Answer = null;

    if (flags.prepare) {
        try keep_plugins(here, db_path, answer);
    }

    // What does not open is said already; only a site that does is worth looking at. Its own
    // tests run on both releases whenever the release it runs is named and it has some.
    const tests = if (flags.against.len > 0) try tests_folder(init, site) else "";

    if ((flags.pages or tests.len > 0) and flags.against.len > 0 and answer.ok) {
        const compared = try side_by_side(prepared, site, db_path, flags, binary, updates, tests);
        var worse: std.ArrayList(check.Problem) = .empty;
        var already: std.ArrayList(check.Problem) = .empty;

        if (compared.pages) |pages| {
            for (pages.problems) |one| {
                try worse.append(arena, .{
                    .kind = .page,
                    .where = one.path,
                    .why = one.why,
                });
            }
        }

        if (compared.tests) |ran| {
            for (ran.failing) |one| {
                try worse.append(arena, .{
                    .kind = .@"test",
                    .where = one.title,
                    .why = one.why,
                });
            }

            for (ran.broken) |one| {
                try already.append(arena, .{
                    .kind = .@"test",
                    .where = one.title,
                    .why = one.why,
                });
            }
        }

        answer = try check.compared(arena, try check.with(arena, found, worse.items), before);
        answer.already = try std.mem.concat(arena, check.Problem, &.{
            answer.already,
            already.items,
        });

        if (compared.pages) |pages| {
            answer.pages = .{
                .same = pages.same,
                .changed = pages.changed,
                .broken = pages.broken,
                .left = pages.left,
                .report = pages.page,
            };
            pages_found = pages;
        }

        if (compared.tests) |ran| {
            answer.tests = .{
                .passed = ran.passed,
                .failing = @intCast(ran.failing.len),
                .broken = @intCast(ran.broken.len),
                .fixed = ran.fixed,
                .not_run = ran.not_run,
            };
        }
    }

    return .{
        .answer = answer,
        .fits = first,
        .copy = copied,
        .pages = pages_found,
    };
}

/// Every page of the site on the release it runs and on this one. `here` is the copy this one
/// has opened; the other serves a copy of its own.
fn side_by_side(
    here: Copy,
    site: gate.backup.Site,
    db_path: [:0]const u8,
    flags: Flags,
    binary: []const u8,
    updates: []const u8,
    /// The site's tests folder, run on both; empty for none.
    tests: []const u8,
) !pages_compared.Compared {
    std.debug.assert(flags.against.len > 0);

    const arena = here.init.arena.allocator();
    const io = here.init.io;
    const cwd = std.Io.Dir.cwd();
    const root = try std.mem.concat(arena, u8, &.{ here.root, "-before" });

    try cwd.deleteTree(io, root);
    // Dropped error: said; a copy left behind holds nothing the site lacks.
    defer cwd.deleteTree(io, root) catch |err| {
        std.log.warn("removing the copy {s}: {t}", .{ root, err });
    };
    try copy_site(site, arena, db_path, root);

    const named = try here.process(&.{ flags.against, "--version" });
    const release = if (named) |said| earlier_release.release_of(said.stdout) else null;
    const databases = [_][]const u8{ root, "data", site.database };
    const against = try cwd.realPathFileAlloc(io, flags.against, arena);
    // Copies the site's tests run on keep what they send for the tests to read.
    const copy_kind = if (tests.len > 0) @import("project.zig").test_copy_name else "check";

    return pages_compared.run(here.init, .{
        .binary = against,
        .database = try std.fs.path.joinZ(arena, &databases),
        .folder = try folder_of(arena, io, root),
        .name = if (release) |number|
            try std.fmt.allocPrint(arena, "Publr {s}", .{number})
        else
            "The Publr it runs",
        .copy = copy_kind,
    }, .{
        .binary = binary,
        .database = try arena.dupeSentinel(u8, here.database, 0),
        .folder = here.folder,
        .name = "Publr " ++ version,
        .copy = copy_kind,
    }, try std.fs.path.join(arena, &.{ updates, "compared" }), .{
        .project = site.project_dir,
        .look = flags.pages,
        .tests = tests,
    });
}

/// The site whose database is at `db_path` copied into `root`, its data and its project.
pub fn copy_site(
    site: gate.backup.Site,
    arena: std.mem.Allocator,
    db_path: [:0]const u8,
    root: []const u8,
) !void {
    std.debug.assert(root.len > 0);

    var runtime = try db.Runtime.init(.{});
    defer runtime.deinit();
    var connection = try db.open(&runtime, db_path);
    defer connection.close();

    try gate.backup.copy_to(site, &connection, arena, root);
}

/// Where the copy runs: its project folder, which is its data folder when the site's are one.
pub fn folder_of(arena: std.mem.Allocator, io: std.Io, root: []const u8) ![]const u8 {
    std.debug.assert(root.len > 0);

    const apart = try std.fs.path.join(arena, &.{ root, "site" });

    return if (server.exists(io, apart)) apart else try std.fs.path.join(arena, &.{ root, "data" });
}

/// What the release the site runs found on a copy.
const Before = struct {
    found: check.Found,
    /// Whether it drew the pages itself; one before 0.11 only says which plugins did not load.
    pages: bool,
};

const Copy = struct {
    init: std.process.Init,
    root: []const u8,
    database: []const u8,
    folder: []const u8,
    /// Plugin modules built for the release looking; empty for none.
    modules: []const u8 = "",

    /// Those of `problems` that `binary`, a release before 0.11, cannot answer either: it
    /// serves a copy of its own, beside this one, as the site is now.
    fn asked_of(
        here: Copy,
        site: gate.backup.Site,
        db_path: [:0]const u8,
        binary: []const u8,
        release: []const u8,
        problems: []const check.Problem,
    ) ![]const check.Problem {
        std.debug.assert(binary.len > 0);
        std.debug.assert(release.len > 0);

        const arena = here.init.arena.allocator();
        const io = here.init.io;
        const cwd = std.Io.Dir.cwd();
        const root = try std.mem.concat(arena, u8, &.{ here.root, "-asked" });

        try cwd.deleteTree(io, root);
        // Dropped error: said; a copy left behind holds nothing the site lacks.
        defer cwd.deleteTree(io, root) catch |err| {
            std.log.warn("removing the copy {s}: {t}", .{ root, err });
        };
        try copy_site(site, arena, db_path, root);

        const databases = [_][]const u8{ root, "data", site.database };

        return asked.broken_there(here.init, .{
            .binary = try cwd.realPathFileAlloc(io, binary, arena),
            .database = try std.fs.path.joinZ(arena, &databases),
            .folder = try folder_of(arena, io, root),
            .name = try std.fmt.allocPrint(arena, "Publr {s}", .{release}),
        }, problems);
    }

    /// What the release the site runs finds on the copy; null when it could not say.
    fn before(here: Copy, binary: []const u8) !?Before {
        std.debug.assert(binary.len > 0);

        const found = try here.open(binary, "") orelse {
            const said = try here.earlier(binary) orelse return null;

            return .{
                .found = said,
                .pages = false,
            };
        };

        for (found.problems) |problem| {
            // It serves the site now: a copy it cannot open says nothing about the move.
            if (problem.kind == .opening or problem.kind == .database) {
                return null;
            }
        }

        return .{
            .found = found,
            .pages = true,
        };
    }

    /// What a release with no such check says as it builds the copy's pages.
    fn earlier(here: Copy, binary: []const u8) !?check.Found {
        std.debug.assert(binary.len > 0);

        const named = try here.process(&.{ binary, "--version" }) orelse return null;
        const release = earlier_release.release_of(named.stdout) orelse return null;
        const out = try std.fs.path.join(here.init.arena.allocator(), &.{ here.root, "earlier" });
        const built = try here.process(&.{
            binary,
            "--db",
            here.database,
            "build",
            "--out",
            out,
        }) orelse return null;

        return try earlier_release.found(here.init.arena.allocator(), release, built.stderr);
    }

    /// A process run in the copy's folder; null when it did not end in time.
    fn process(here: Copy, argv: []const []const u8) !?std.process.RunResult {
        std.debug.assert(argv.len > 0);

        return std.process.run(here.init.arena.allocator(), here.init.io, .{
            .argv = argv,
            .cwd = .{
                .path = here.folder,
            },
            .stdout_limit = .limited(said_bytes_max),
            .stderr_limit = .limited(said_bytes_max),
            .timeout = .{
                .duration = .{
                    .raw = .fromSeconds(limit_s),
                    .clock = .awake,
                },
            },
        }) catch |err| switch (err) {
            error.Timeout => return null,
            else => return err,
        };
    }

    /// `binary`'s look at the copy. With `named` (the release it is), however it ends is an
    /// answer; with none, null when it has no such command.
    fn open(here: Copy, binary: []const u8, named: []const u8) !?check.Found {
        std.debug.assert(binary.len > 0);

        const arena = here.init.arena.allocator();
        const io = here.init.io;
        const cwd = std.Io.Dir.cwd();
        const answer = try std.fs.path.join(arena, &.{ here.root, "answer.json" });

        cwd.deleteFile(io, answer) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };

        const argv = [_][]const u8{
            binary,
            "--db",
            here.database,
            "site",
            opened.command,
            answer,
            here.modules,
        };
        const given = argv[0 .. argv.len - @intFromBool(here.modules.len == 0)];
        const ended = try here.process(given) orelse
            return stopped(arena, named, .opening, "It was still not done " ++
                "after 10 minutes, so it was stopped.");

        if (ended.term == .exited and ended.term.exited == 0 and server.exists(io, answer)) {
            const text = try cwd.readFileAlloc(io, answer, arena, .limited(answer_bytes_max));

            // JSON at the edge: the answer file another release may have written.
            return try std.json.parseFromSliceLeaky(check.Found, arena, text, .{
                .ignore_unknown_fields = true,
                .allocate = .alloc_always,
            });
        }

        if (named.len == 0) {
            return null;
        }

        const refused = ended.term == .exited and ended.term.exited == opened.refused_exit;
        const said = try errors_of(arena, ended.stderr);

        return stopped(arena, named, if (refused) .database else .opening, if (said.len > 0)
            said
        else
            "It ended without saying why.");
    }
};

fn stopped(
    arena: std.mem.Allocator,
    named: []const u8,
    kind: check.Kind,
    why: []const u8,
) !?check.Found {
    std.debug.assert(why.len > 0);

    if (named.len == 0) {
        return null;
    }

    const problems = try arena.alloc(check.Problem, 1);

    problems[0] = .{
        .kind = kind,
        .where = if (kind == .database) "database" else "site",
        .why = why,
    };

    return .{
        .publr = named,
        .problems = problems,
    };
}

/// What a process that failed said, its error lines only; else the last lines it wrote.
fn errors_of(arena: std.mem.Allocator, stderr: []const u8) ![]const u8 {
    std.debug.assert(stderr.len <= said_bytes_max);

    const tail_max = 600;
    var said: std.ArrayList(u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, stderr, '\n');

    while (lines.next()) |line| {
        const marker = "ERROR: ";

        if (!std.mem.startsWith(u8, line, marker) or std.mem.endsWith(u8, line, "Refused")) {
            continue;
        }

        const text = std.mem.trim(u8, line[marker.len..], " ");

        try said.print(arena, "{s}{s}", .{ if (said.items.len > 0) "; " else "", text });
    }

    if (said.items.len > 0) {
        return said.items;
    }

    const whole = std.mem.trim(u8, stderr, " \n");

    return whole[whole.len -| tail_max..];
}

/// The modules of the plugins this release moves, kept for the start that takes the site
/// over (`plugin_refit.zig`); what an earlier check kept goes.
fn keep_plugins(here: Copy, db_path: []const u8, answer: check.Report) !void {
    std.debug.assert(answer.publr.len > 0);

    const arena = here.init.arena.allocator();
    const io = here.init.io;
    const cwd = std.Io.Dir.cwd();
    const kept = try plugin_refit.prepared_dir(arena, db_path, answer.publr);

    try cwd.deleteTree(io, std.fs.path.dirname(kept).?);

    if (answer.plugins.len == 0) {
        return;
    }

    try cwd.createDirPath(io, kept);

    for (answer.plugins) |moved| {
        const from = try std.fmt.allocPrint(arena, "{s}/data/plugins/{s}.wasm", .{
            here.root,
            moved.hash,
        });
        const to = try std.fmt.allocPrint(arena, "{s}/{s}.wasm", .{ kept, moved.name });

        try cwd.copyFile(from, cwd, to, io, .{});
    }
}

fn write(out: *std.Io.Writer, answer: check.Report) !void {
    std.debug.assert(answer.publr.len > 0);

    // A site this release lacks something for is never copied.
    if (answer.plugins_checked + answer.pages_checked > 0) {
        try out.print("checked    {d} plugins, {d} pages and islands, on Publr {s}\n", .{
            answer.plugins_checked,
            answer.pages_checked,
            answer.publr,
        });
    }

    try site_fits.write_items(out, "leaving   ", answer.leaving);

    for (answer.plugins) |moved| {
        try out.print("plugin     {s} moves from {s} to {s}\n", .{
            moved.name,
            moved.from,
            moved.to,
        });

        for (moved.asks) |ask| {
            try out.print("           it asks, and waits for you: {s}\n", .{ask});
        }
    }

    try write_problems(out, "stops it  ", answer.problems);

    if (answer.more > 0) {
        try out.print("           and {d} more\n", .{answer.more});
    }

    try write_problems(out, "broken now", answer.already);

    if (answer.pages) |pages| {
        try out.print("pages      {d} the same, {d} changed, {d} broken", .{
            pages.same,
            pages.changed,
            pages.broken,
        });

        if (pages.left > 0) {
            try out.print(", {d} not looked at", .{pages.left});
        }

        try out.writeByte('\n');
    }

    if (answer.tests) |tests| written: {
        if (tests.not_run.len > 0) {
            try out.print("tests      not run: {s}\n", .{tests.not_run});
            break :written;
        }

        try out.print("tests      {d} pass on both", .{tests.passed});

        if (tests.failing > 0) {
            try out.print("; {d} fail only on this release", .{tests.failing});
        }

        if (tests.broken > 0) {
            try out.print("; {d} fail on both, broken already", .{tests.broken});
        }

        if (tests.fixed > 0) {
            try out.print("; {d} pass now and failed before", .{tests.fixed});
        }

        try out.writeByte('\n');
    }

    if (answer.report.len > 0) {
        try out.print("report     what each check found, in your browser: {s}\n", .{
            answer.report,
        });
    }

    const said = if (answer.ok) "This site can move to" else "This site can't move yet to";

    try out.print("{s} Publr {s}.\n", .{ said, answer.publr });
}

fn write_problems(
    out: *std.Io.Writer,
    label: []const u8,
    problems: []const check.Problem,
) !void {
    std.debug.assert(label.len == 10);
    std.debug.assert(problems.len <= check.problems_max);

    for (problems, 0..) |problem, index| {
        // A template that fails fails on every page it draws: said once, the rest counted.
        if (counted_before(problems[0..index], problem)) {
            continue;
        }

        const others = alike(problems[index + 1 ..], problem);

        try out.print("{s} {t} {s}", .{ label, problem.kind, problem.where });

        if (others > 0) {
            try out.print(" and {d} more", .{others});
        }

        if (problem.file.len > 0) {
            try out.print(" ({s})", .{problem.file});
        }

        try out.print(": {s}\n", .{std.mem.trimEnd(u8, problem.why, "\n")});
    }
}

/// Two pages drawn by one template that failed for one reason.
fn same(left: check.Problem, right: check.Problem) bool {
    std.debug.assert(left.where.len > 0);

    return left.kind == .page and right.kind == .page and
        std.mem.eql(u8, left.file, right.file) and std.mem.eql(u8, left.why, right.why);
}

fn counted_before(earlier: []const check.Problem, problem: check.Problem) bool {
    std.debug.assert(earlier.len <= check.problems_max);

    return alike(earlier, problem) > 0;
}

fn alike(problems: []const check.Problem, problem: check.Problem) u32 {
    std.debug.assert(problems.len <= check.problems_max);

    var count: u32 = 0;

    for (problems) |one| {
        count += @intFromBool(same(one, problem));
    }

    return count;
}

test "site check's flags" {
    const given = flags_of(&.{ "--against", "/usr/local/bin/publr", "--json" }).?;

    try std.testing.expect(given.json and !given.prepare);
    try std.testing.expectEqualStrings("/usr/local/bin/publr", given.against);
    try std.testing.expect(flags_of(&.{"--against"}) == null);
    try std.testing.expect(flags_of(&.{"--nope"}) == null);
}

test "a release that fails is quoted by its error lines, or by the end of what it wrote" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const said = try errors_of(arena, "=====\nERROR: a column is missing\n\nERROR: X Refused\n");

    try std.testing.expectEqualStrings("a column is missing", said);
    try std.testing.expectEqualStrings("panic: oh", try errors_of(arena, "panic: oh\n"));
}

/// The site's tests folder (`tests` in its project), when it holds a test file; empty when not.
fn tests_folder(init: std.process.Init, site: gate.backup.Site) ![]const u8 {
    std.debug.assert(site.project_dir.len > 0);

    const arena = init.arena.allocator();
    const folder = try std.fs.path.join(arena, &.{ site.project_dir, "tests" });
    var dir = std.Io.Dir.cwd().openDir(init.io, folder, .{
        .iterate = true,
    }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return "",
        else => return err,
    };
    defer dir.close(init.io);
    var walker = try dir.walk(arena);
    defer walker.deinit();

    while (try walker.next(init.io)) |entry| {
        const name = entry.path;
        const test_file = std.mem.endsWith(u8, name, ".spec.ts") or
            std.mem.endsWith(u8, name, ".spec.js") or
            std.mem.endsWith(u8, name, ".test.ts") or
            std.mem.endsWith(u8, name, ".test.js");

        const installed = std.mem.indexOf(u8, name, "node_modules") != null;

        if (entry.kind == .file and test_file and !installed) {
            return folder;
        }
    }

    return "";
}
