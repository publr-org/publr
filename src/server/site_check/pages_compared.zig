//! Every page of the site on the release it runs and on the one it would move to, side by side
//! (`publr site check --pages`): each release serves a copy of its own, on this computer alone,
//! and a browser looks at both (`site_tests/compare.zig`). The copies hold the same content, so
//! what differs is the release's doing.
//!
//! A served copy must not reach anyone. Before either starts, the work that waited in it is
//! dropped (emails, webhooks, jobs, changes for later), with the keys it signs in elsewhere
//! with and whoever it trusts to sign people in; then it runs as a copy (`PUBLR_COPY`), offline
//! (`PUBLR_EGRESS=off`).

const std = @import("std");
const builtin = @import("builtin");
const db = @import("../../lib/db.zig");
const compare = @import("../../site_tests/compare.zig");
const site_tests = @import("../../site_tests/run.zig");
const test_copy = @import("../test_copy.zig");
const Helpers = @import("../test_copy_helpers.zig").Helpers;

/// How long a release may take to start: it builds every page first.
const start_limit_ms: u32 = 5 * 60 * 1000;
const poll_ms: u32 = 100;

/// What a copy waits to do and what it could do it with, in the order it goes.
const emptied = [_][]const u8{
    "job_queue",
    "job_answers",
    "webhook_deliveries",
    "scheduled_changes",
    "background_work",
    "secrets",
    "connections",
    "sign_on_tokens",
    "sign_in_codes",
};

pub const Side = struct {
    binary: []const u8,
    database: [:0]const u8,
    /// Its project folder.
    folder: []const u8,
    /// What people call it: `Publr 0.10.1`.
    name: []const u8,
    /// What `PUBLR_COPY` says: a copy for the update check, or one for a site's tests
    /// (`project.test_copy_name`), whose clock moves and which keeps its messages.
    copy: []const u8 = "check",
};

pub const Options = struct {
    pages: u32 = compare.pages_default,
    /// The site's own project folder, where its tests' last run is kept
    /// (`test-results/last.json`): the addresses they went to are compared too.
    project: []const u8 = "",
    /// Whether every page is looked at on both (`--pages`).
    look: bool = true,
    /// The site's tests folder, run on both when it holds tests; empty for none.
    tests: []const u8 = "",
};

/// The most kinds of account signed in, and addresses taken from the tests.
const visitors_max: u32 = 4;
const visited_max: u32 = 40;
const last_bytes_max: u32 = 16 << 20;

pub fn run(
    init: std.process.Init,
    before: Side,
    after: Side,
    /// Where the pictures go.
    results: []const u8,
    options: Options,
) !Compared {
    std.debug.assert(!std.mem.eql(u8, before.database, after.database));
    std.debug.assert(options.look or options.tests.len > 0);

    const arena = init.arena.allocator();
    const visitors = try sign_in_both(init.io, arena, before.database, after.database);
    const paths = try visited_by_tests(init.io, arena, options.project);
    const ports = try free_ports(init.io);
    var first: Serving = try .start(init, before, ports[0]);
    defer first.stop();
    var second: Serving = try .start(init, after, ports[1]);
    defer second.stop();

    try first.ready();
    try second.ready();

    // Quiet: it prints nothing of its own.
    var nowhere: std.Io.Writer.Discarding = .init(&.{});
    var compared: Compared = .{};

    if (options.look) {
        compared.pages = try compare.look(init, &nowhere.writer, .{
            .before = first.url,
            .after = second.url,
            .names = .{
                .before = before.name,
                .after = after.name,
            },
            .pages = options.pages,
            .paths = paths,
            .visitors = visitors,
            .quiet = true,
            .results = results,
        });
    }

    // The tests last: they buy and sign in, and the pages are compared as they were.
    const browser = @import("../../site_tests/browser.zig");
    const no_browser = if (browser.find(init, false)) |_| false else |err| err == error.NoBrowser;

    if (options.tests.len > 0 and no_browser) {
        compared.tests = .{
            .not_run = "there is no browser here",
        };
    } else if (options.tests.len > 0) {
        const was = try tests_on(init, before, first.url, results, "tests-before", options);
        const now = try tests_on(init, after, second.url, results, "tests-after", options);

        compared.tests = try tests_compared(arena, was, now, before.name, after.name);
    }

    return compared;
}

/// What comparing the two found: the pages when they were looked at, the site's tests when it
/// has some.
pub const Compared = struct {
    pages: ?compare.Answer = null,
    tests: ?Tests = null,
};

/// The site's tests on both releases. Only one that passes before and fails after is the new
/// release's doing.
pub const Tests = struct {
    /// Passed on both.
    passed: u32 = 0,
    /// Failed on both: broken already.
    broken: []const Failed = &.{},
    /// Passed on the release the site runs, failed on the new one.
    failing: []const Failed = &.{},
    /// Failed before, pass now.
    fixed: u32 = 0,
    /// Why they did not run, when they did not.
    not_run: []const u8 = "",

    pub const Failed = struct {
        title: []const u8,
        why: []const u8,
    };
};

const Ran = struct {
    title: []const u8,
    status: []const u8,
    @"error": ?struct {
        message: []const u8 = "",
    } = null,
};

/// The site's tests run on the copy `side` serves at `url`, as `publr test` runs them, with the
/// copy's own helpers; each test's title and how it ended.
fn tests_on(
    init: std.process.Init,
    side: Side,
    url: []const u8,
    results: []const u8,
    name: []const u8,
    options: Options,
) ![]const Ran {
    std.debug.assert(url.len > 0);

    const arena = init.arena.allocator();
    const kept = try std.fs.path.join(arena, &.{ results, name });
    var helpers: Helpers = .{
        .io = init.io,
        .gpa = init.gpa,
        .keep = arena,
        .database = side.database,
        .folder = side.folder,
    };
    var nowhere: std.Io.Writer.Discarding = .init(&.{});
    const args = [_][]const u8{ options.tests, "--json", "--results", kept };

    // What they found is read from where the run keeps it; how it ended says nothing more.
    _ = site_tests.run(init, &nowhere.writer, &args, url, .{
        .context = &helpers,
        .answer = test_copy.answer,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        // Dropped error: logged; tests that could not run (no browser, no test files) leave
        // the pages compared without them.
        else => {
            std.log.info("the site's tests on {s} did not run: {t}", .{ side.name, err });
            return &.{};
        },
    };

    const path = try std.fs.path.join(arena, &.{ kept, "last.json" });
    const limit: std.Io.Limit = .limited(last_bytes_max);
    const read = std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, limit);
    const text = read catch |err| switch (err) {
        // No run kept nothing; no test is then new on either.
        error.FileNotFound => return &.{},
        else => return err,
    };
    const Last = struct {
        tests: []const Ran = &.{},
    };
    // JSON at the edge: the run as `publr test` kept it.
    const last = try std.json.parseFromSliceLeaky(Last, arena, text, .{
        .ignore_unknown_fields = true,
    });

    return last.tests;
}

fn tests_compared(
    arena: std.mem.Allocator,
    was: []const Ran,
    now: []const Ran,
    before: []const u8,
    after: []const u8,
) !Tests {
    var tests: Tests = .{};
    var broken: std.ArrayList(Tests.Failed) = .empty;
    var failing: std.ArrayList(Tests.Failed) = .empty;

    for (now) |one| {
        const failed = std.mem.eql(u8, one.status, "failed");
        var failed_before = false;

        for (was) |earlier| {
            if (std.mem.eql(u8, earlier.title, one.title)) {
                failed_before = !std.mem.eql(u8, earlier.status, "passed");
                break;
            }
        } else {
            // A test that did not run before is judged on its own.
            failed_before = false;
        }

        const why = if (one.@"error") |said| said.message else "";

        if (failed and failed_before) {
            try broken.append(arena, .{
                .title = one.title,
                .why = try std.fmt.allocPrint(arena, "fails on {s} too: {s}", .{ before, why }),
            });
        } else if (failed) {
            try failing.append(arena, .{
                .title = one.title,
                .why = try std.fmt.allocPrint(arena, "passes on {s}, fails on {s}: {s}", .{
                    before,
                    after,
                    why,
                }),
            });
        } else if (std.mem.eql(u8, one.status, "passed")) {
            tests.passed += 1;
            tests.fixed += @intFromBool(failed_before);
        }
    }

    tests.broken = broken.items;
    tests.failing = failing.items;

    return tests;
}

/// The copy at `database` left with nothing to send and nothing to send it with.
fn silence(database: [:0]const u8) !void {
    std.debug.assert(database.len > 0);

    var runtime = try db.Runtime.init(.{});
    defer runtime.deinit();
    var connection = try db.Db.open(&runtime, database, .{
        .busy_timeout_ms = db.busy_timeout_ms,
    });
    defer connection.close();

    // An order's email keeps its key to the job that sends it: both go at once.
    try connection.exec("PRAGMA foreign_keys = OFF");

    inline for (emptied) |table| {
        if (try has(&connection, table)) {
            try connection.exec("DELETE FROM " ++ table);
        }
    }

    if (try has(&connection, "settings")) {
        try connection.exec("DELETE FROM settings WHERE key LIKE 'sign_on.%'");
    }
}

fn has(connection: *db.Db, table: []const u8) !bool {
    std.debug.assert(table.len > 0);

    var there = try connection.prepare(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1",
    );
    defer there.finalize();

    try there.bind_text(1, table);

    return there.step();
}

/// `P_PID`, the same on Linux and macOS.
const one_process: c_uint = 1;
/// `WEXITED`, the same on both too.
const only_ended: c_int = 4;
/// `WNOWAIT`: what it finds is still there to be waited for.
const only_look: c_int = if (builtin.os.tag == .linux) 0x0100_0000 else 0x20;

extern "c" fn waitid(kind: c_uint, id: c_uint, about: *std.c.siginfo_t, options: c_int) c_int;

pub const Serving = struct {
    init: std.process.Init,
    child: std.process.Child,
    url: []const u8,
    port: u16,
    name: []const u8,

    pub fn start(init: std.process.Init, side: Side, port: u16) !Serving {
        std.debug.assert(side.binary.len > 0);

        try silence(side.database);

        const arena = init.arena.allocator();
        const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{port});
        var environment = try init.environ_map.clone(arena);

        try environment.put("PUBLR_COPY", side.copy);
        try environment.put("PUBLR_EGRESS", "off");
        // Neither looks for a release of its own to move to.
        try environment.put("PUBLR_UPDATES", "managed");

        const child = try std.process.spawn(init.io, .{
            .argv = &.{
                side.binary,
                "--db",
                side.database,
                "serve",
                "--port",
                try std.fmt.allocPrint(arena, "{d}", .{port}),
                "--url",
                url,
            },
            .cwd = .{
                .path = side.folder,
            },
            .environ_map = &environment,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });

        return .{
            .init = init,
            .child = child,
            .url = url,
            .port = port,
            .name = side.name,
        };
    }

    /// Waits until it answers.
    pub fn ready(serving: *Serving) !void {
        std.debug.assert(serving.port > 0);

        const io = serving.init.io;
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", serving.port);
        var waited: u32 = 0;

        while (waited < start_limit_ms and !serving.ended()) : (waited += poll_ms) {
            if (address.connect(io, .{
                .mode = .stream,
            })) |stream| {
                stream.close(io);
                return;
            } else |err| {
                if (err != error.ConnectionRefused) {
                    return err;
                }
            }

            try io.sleep(.fromMilliseconds(poll_ms), .awake);
        }

        std.log.err("{s} did not start on a copy of the site{s}", .{
            serving.name,
            if (serving.ended()) ": it ended by itself" else "",
        });
        return error.DidNotStart;
    }

    /// Whether it stopped by itself: nothing will answer any more.
    fn ended(serving: *const Serving) bool {
        std.debug.assert(serving.port > 0);

        const pid = serving.child.id orelse return true;
        var about: std.c.siginfo_t = undefined;

        @memset(std.mem.asBytes(&about), 0);

        // Looked at, never taken: `stop` waits for it.
        const options = only_ended | std.c.W.NOHANG | only_look;

        const asked = waitid(one_process, @intCast(pid), &about, options);

        return asked == 0 and @backingInt(about.signo) != 0;
    }

    pub fn stop(serving: *Serving) void {
        std.debug.assert(serving.port > 0);

        serving.child.kill(serving.init.io);
        serving.* = undefined;
    }
};

/// Two ports nothing here listens on now; both held until both are known, so they differ.
pub fn free_ports(io: std.Io) ![2]u16 {
    const any = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var first = try any.listen(io, .{});
    defer first.deinit(io);
    var second = try any.listen(io, .{});
    defer second.deinit(io);

    const ports = [2]u16{
        first.socket.address.getPort(),
        second.socket.address.getPort(),
    };

    std.debug.assert(ports[0] > 0 and ports[0] != ports[1]);

    return ports;
}

test "the two ports are never the same" {
    for (0..20) |_| {
        const ports = try free_ports(std.testing.io);

        try std.testing.expect(ports[0] != ports[1]);
    }
}

test "a copy to be served has nothing waiting to leave it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    const dir = try scratch.dir.realPathFileAlloc(std.testing.io, ".", arena);
    const path = try std.fmt.allocPrintSentinel(arena, "{s}/publr.db", .{dir}, 0);

    {
        var runtime = try db.Runtime.init(.{});
        defer runtime.deinit();
        var connection = try db.Db.open(&runtime, path, .{});
        defer connection.close();

        try connection.exec("CREATE TABLE job_queue (id INTEGER)");
        try connection.exec("INSERT INTO job_queue VALUES (1), (2)");
        try connection.exec("CREATE TABLE settings (key TEXT, value TEXT)");
        try connection.exec("INSERT INTO settings VALUES ('sign_on.url', 'x'), ('title', 'Tea')");
    }

    try silence(path);

    var runtime = try db.Runtime.init(.{});
    defer runtime.deinit();
    var connection = try db.Db.open(&runtime, path, .{});
    defer connection.close();

    var left = try connection.prepare(
        "SELECT (SELECT count(*) FROM job_queue), (SELECT count(*) FROM settings)",
    );
    defer left.finalize();

    try std.testing.expect(try left.step());

    const counts = try left.read(struct {
        jobs: i64,
        settings: i64,
    }, arena);

    try std.testing.expectEqual(0, counts.jobs);
    try std.testing.expectEqual(1, counts.settings);
}

/// One person of each kind of account the site has (its first account of each type, as
/// `user_types` holds them) signed in on both copies with the same session, so both draw
/// their pages for the same person. A copy that does not take it leaves that kind out.
fn sign_in_both(
    io: std.Io,
    arena: std.mem.Allocator,
    before: [:0]const u8,
    after: [:0]const u8,
) ![]const compare.Visitor {
    std.debug.assert(!std.mem.eql(u8, before, after));

    var runtime = try db.Runtime.init(.{});
    defer runtime.deinit();
    var first = try db.Db.open(&runtime, after, .{
        .busy_timeout_ms = db.busy_timeout_ms,
    });
    defer first.close();
    var second = try db.Db.open(&runtime, before, .{
        .busy_timeout_ms = db.busy_timeout_ms,
    });
    defer second.close();

    if (!try has(&first, "user_types") or !try has(&first, "sessions")) {
        return &.{};
    }

    const identity = @import("../../adapters/rest/identity.zig");
    const set_up = try @import("../../store/settings.zig").get(
        &first,
        arena,
        @import("../../operations/project.zig").setup_key,
    );
    const names: identity.CookieNames = if (set_up) |secret|
        try identity.cookie_names(arena, secret)
    else
        .{
            .session = identity.cookie_name,
            .hint = identity.hint_cookie_name,
            .visitor = "",
            .staff = identity.staff_cookie_name,
        };

    var kinds = try first.prepare(
        "SELECT user_type, MIN(user_id) FROM user_types GROUP BY user_type " ++
            "ORDER BY user_type LIMIT ?1",
    );
    defer kinds.finalize();

    try kinds.bind_int(1, visitors_max);

    const Kind = struct {
        name: []const u8,
        user: []const u8,
    };
    var visitors: std.ArrayList(compare.Visitor) = .empty;
    const now_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();

    while (try kinds.step()) {
        const kind = try kinds.read(Kind, arena);
        var id_raw: [12]u8 = undefined;
        var secret: [32]u8 = undefined;

        io.random(&id_raw);
        io.random(&secret);

        const id = std.fmt.bytesToHex(id_raw, .lower);
        var hash: [32]u8 = undefined;

        std.crypto.hash.sha2.Sha256.hash(&secret, &hash, .{});

        const token = try std.fmt.allocPrint(arena, "{s}.{s}", .{
            &id,
            &std.fmt.bytesToHex(secret, .lower),
        });
        const both = [_]*db.Db{ &first, &second };
        var taken = true;

        for (both) |connection| {
            add_session(connection, &id, &hash, kind.user, now_ms) catch |err| {
                std.log.info("pages compared: a copy did not take a {s}'s session: {t}", .{
                    kind.name,
                    err,
                });
                taken = false;
            };
        }

        if (!taken) {
            continue;
        }

        const cookies = try arena.dupe(compare.Visitor.Cookie, &.{
            .{
                .name = names.session,
                .value = token,
            },
            .{
                .name = names.hint,
                .value = "1",
            },
        });

        try visitors.append(arena, .{
            .name = kind.name,
            .cookies = cookies,
        });
    }

    return visitors.items;
}

/// A session of an hour for `user`, as `store/sessions.zig` writes one.
fn add_session(
    connection: *db.Db,
    id: []const u8,
    hash: *const [32]u8,
    user: []const u8,
    now_ms: i64,
) !void {
    std.debug.assert(id.len == 24);

    var statement = try connection.prepare(
        "INSERT INTO sessions (id, secret_hash, user_id, expires_at, created_at) " ++
            "VALUES (?1, ?2, ?3, ?4, ?5)",
    );
    defer statement.finalize();

    try statement.bind_text(1, id);
    try statement.bind_blob(2, hash);
    try statement.bind_text(3, user);
    try statement.bind_int(4, now_ms + std.time.ms_per_hour);
    try statement.bind_int(5, now_ms);
    try statement.exec();
}

/// The addresses the site's tests last went to (`test-results/last.json` in `project`), each
/// a path with its query; none when they never ran there.
fn visited_by_tests(
    io: std.Io,
    arena: std.mem.Allocator,
    project: []const u8,
) ![]const []const u8 {
    if (project.len == 0) {
        return &.{};
    }

    const path = try std.fs.path.join(arena, &.{ project, "test-results", "last.json" });
    const limit: std.Io.Limit = .limited(last_bytes_max);
    const read = std.Io.Dir.cwd().readFileAlloc(io, path, arena, limit);
    const text = read catch |err| switch (err) {
        // Tests that never ran, or a file that went, leave the links alone.
        error.FileNotFound => return &.{},
        else => return err,
    };
    const Last = struct {
        tests: []const struct {
            visited: []const []const u8 = &.{},
        } = &.{},
    };
    // JSON at the edge: the run as `publr test` kept it.
    const last = std.json.parseFromSliceLeaky(Last, arena, text, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        // Dropped error: a run that does not read (cut off, or kept by another release)
        // leaves the links alone.
        else => return &.{},
    };
    var paths: std.ArrayList([]const u8) = .empty;

    for (last.tests) |one| {
        for (one.visited) |url| {
            const scheme = std.mem.indexOf(u8, url, "://") orelse continue;
            const slash = std.mem.indexOfScalarPos(u8, url, scheme + 3, '/') orelse continue;
            const where = url[slash..];
            const bare = where[0 .. std.mem.indexOfScalar(u8, where, '#') orelse where.len];

            if (paths.items.len >= visited_max) {
                break;
            }

            for (paths.items) |known| {
                if (std.mem.eql(u8, known, bare)) {
                    break;
                }
            } else {
                try paths.append(arena, bare);
            }
        }
    }

    return paths.items;
}
