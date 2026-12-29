//! The jobs plugins queued (`job_queue`). Code queues one in its own transaction, so a
//! rolled-back write queues nothing; the worker claims the due ones, runs
//! them, and removes them, or moves them later when they fail, until the last attempt.
const std = @import("std");
const db = @import("../lib/db.zig");

pub const Error = db.Error || error{OutOfMemory};

/// Who core's own jobs belong to: its outside work, queued as a plugin's is.
pub const core = "publr";
/// Jobs one pass runs: the rest wait for the next.
pub const take_max: u32 = 64;
/// The largest input a job is queued with, as JSON.
pub const input_bytes_max: u32 = 64 << 10;
/// What a failed job keeps of its problem.
pub const problem_len_max: u32 = 1024;

/// One claimed job, in the column order of `claim`.
pub const Claimed = struct {
    id: i64,
    plugin: []const u8,
    name: []const u8,
    input: []const u8,
    attempts: i64,
    /// What its `ctx.t` speaks (`Queued.language`).
    language: []const u8,
    /// When it is cancelled unfinished; 0 for never.
    timeout_at: i64,
    /// The `job_answers` row its result is kept in; empty for a job that returns nothing.
    ticket: []const u8,
    /// The run of background work it reports to (its `.work`); 0 for none yet.
    work: i64,
    /// Its stubbed outside answers (`job.run --fetched`); empty for every other run.
    fetched: []const u8,
};

pub const Queued = struct {
    plugin: []const u8,
    name: []const u8,
    input: []const u8,
    due_at_ms: i64,
    now_ms: i64,
    /// The language its `ctx.t` speaks: the record's or the person's in the call that queued
    /// it (`Ctx.language_queued`); empty, the site's.
    language: []const u8 = "",
    /// When it is cancelled unfinished, retries included: a run a page waits on; 0 for never.
    timeout_at_ms: i64 = 0,
    /// The `job_answers` row its result is kept in, for a job that returns a value.
    ticket: []const u8 = "",
    /// The run of background work it reports to, for a job with `.work`.
    work: i64 = 0,
    /// Stubbed outside answers for this run alone, from a test site's `job.run --fetched`.
    fetched: []const u8 = "",
};

pub fn push(connection: *db.Db, job: Queued) db.Error!void {
    std.debug.assert(job.plugin.len > 0 and job.name.len > 0);
    std.debug.assert(job.input.len > 0 and job.input.len <= input_bytes_max);

    var insert = try connection.prepare(
        "INSERT INTO job_queue (plugin, name, input, due_at, queued_at, language, timeout_at, " ++
            "ticket, work, fetched) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
    );
    defer insert.finalize();

    try insert.bind_text(1, job.plugin);
    try insert.bind_text(2, job.name);
    try insert.bind_text(3, job.input);
    try insert.bind_int(4, job.due_at_ms);
    try insert.bind_int(5, job.now_ms);
    try insert.bind_text(6, job.language);
    try insert.bind_int(7, job.timeout_at_ms);
    try insert.bind_text(8, job.ticket);
    try insert.bind_int(9, job.work);
    try insert.bind_text(10, job.fetched);
    try insert.exec();
}

/// Work kept failed for good without a run: an `on` hook's event too large to wait in the
/// queue.
pub fn push_failed(connection: *db.Db, job: Queued, problem: []const u8) db.Error!void {
    std.debug.assert(job.plugin.len > 0 and job.name.len > 0);
    std.debug.assert(job.input.len > 0 and job.input.len <= input_bytes_max);
    std.debug.assert(problem.len > 0);

    var insert = try connection.prepare(
        "INSERT INTO job_queue (plugin, name, input, due_at, queued_at, attempts, state, " ++
            "problem) VALUES (?1, ?2, ?3, ?4, ?5, 0, 'failed', ?6)",
    );
    defer insert.finalize();

    try insert.bind_text(1, job.plugin);
    try insert.bind_text(2, job.name);
    try insert.bind_text(3, job.input);
    try insert.bind_int(4, job.due_at_ms);
    try insert.bind_int(5, job.now_ms);
    try insert.bind_text(6, problem[0..@min(problem.len, problem_len_max)]);
    try insert.exec();
}

/// The due jobs, up to `max`, each held until `now_ms + claim_ms`: a run lost to a crash is
/// taken up again once its claim passes. The job with the fewest runs waiting first, oldest due
/// first within each: a long queue of one job (a thousand downloads) never holds the others.
pub fn claim(
    connection: *db.Db,
    arena: std.mem.Allocator,
    now_ms: i64,
    claim_ms: i64,
    max: u32,
) Error![]const Claimed {
    std.debug.assert(max > 0 and max <= take_max);
    std.debug.assert(claim_ms > 0);

    var update = try connection.prepare(
        "UPDATE job_queue SET claimed_until = ?1 + ?2 WHERE id IN (SELECT id FROM " ++
            "(SELECT id, due_at, count(*) OVER (PARTITION BY plugin, name) AS queued " ++
            "FROM job_queue WHERE state = 'waiting' AND due_at <= ?1 AND claimed_until <= ?1) " ++
            "ORDER BY queued, due_at, id LIMIT ?3) " ++
            "RETURNING id, plugin, name, input, attempts, language, timeout_at, ticket, work, " ++
            "fetched",
    );
    defer update.finalize();

    try update.bind_int(1, now_ms);
    try update.bind_int(2, claim_ms);
    try update.bind_int(3, max);

    var rows: std.ArrayList(Claimed) = .empty;

    while (try update.step()) {
        std.debug.assert(rows.items.len < max);
        try rows.append(arena, try update.read(Claimed, arena));
    }

    return rows.items;
}

/// The run of background work a claimed job reports to from now on.
pub fn set_work(connection: *db.Db, id: i64, work: i64) db.Error!void {
    std.debug.assert(id > 0);
    std.debug.assert(work > 0);

    var update = try connection.prepare("UPDATE job_queue SET work = ?2 WHERE id = ?1");
    defer update.finalize();

    try update.bind_int(1, id);
    try update.bind_int(2, work);
    try update.exec();
}

/// A job that ran: gone from the queue.
pub fn done(connection: *db.Db, id: i64) db.Error!void {
    std.debug.assert(id > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var delete = try connection.prepare("DELETE FROM job_queue WHERE id = ?1");
    defer delete.finalize();

    try delete.bind_int(1, id);
    try delete.exec();
}

/// A job that failed and runs again at `due_at_ms`.
pub fn retry(connection: *db.Db, id: i64, due_at_ms: i64, problem: []const u8) db.Error!void {
    std.debug.assert(id > 0);
    std.debug.assert(due_at_ms > 0);

    var update = try connection.prepare(
        "UPDATE job_queue SET attempts = attempts + 1, due_at = ?2, claimed_until = 0, " ++
            "problem = ?3 WHERE id = ?1",
    );
    defer update.finalize();

    try update.bind_int(1, id);
    try update.bind_int(2, due_at_ms);
    try update.bind_text(3, problem[0..@min(problem.len, problem_len_max)]);
    try update.exec();
}

/// A job that failed its last attempt: kept, with why, and never run again.
pub fn fail(connection: *db.Db, id: i64, problem: []const u8) db.Error!void {
    std.debug.assert(id > 0);
    std.debug.assert(problem.len > 0);

    var update = try connection.prepare(
        "UPDATE job_queue SET attempts = attempts + 1, state = 'failed', claimed_until = 0, " ++
            "problem = ?2 WHERE id = ?1",
    );
    defer update.finalize();

    try update.bind_int(1, id);
    try update.bind_text(2, problem[0..@min(problem.len, problem_len_max)]);
    try update.exec();
}

/// A failed job run again (Run again): waiting from `now_ms`, its tries counted afresh.
/// Whether there was such a failed job.
pub fn run_again(connection: *db.Db, id: i64, now_ms: i64) db.Error!bool {
    std.debug.assert(id > 0);
    std.debug.assert(now_ms >= 0);

    var update = try connection.prepare(
        "UPDATE job_queue SET state = 'waiting', attempts = 0, due_at = ?2, claimed_until = 0 " ++
            "WHERE id = ?1 AND state = 'failed'",
    );
    defer update.finalize();

    try update.bind_int(1, id);
    try update.bind_int(2, now_ms);
    try update.exec();

    return connection.changes() > 0;
}

/// Failed jobs cleared: the one with `id`, or with `id` 0 every failed run of the job called
/// `name`. How many went.
pub fn forget_failed(connection: *db.Db, id: i64, name: []const u8) db.Error!u32 {
    std.debug.assert(id > 0 or name.len > 0);

    var delete = try connection.prepare(
        "DELETE FROM job_queue WHERE state = 'failed' AND (?1 = 0 OR id = ?1) AND " ++
            "(?2 = '' OR name = ?2)",
    );
    defer delete.finalize();

    try delete.bind_int(1, id);
    try delete.bind_text(2, name);
    try delete.exec();

    return @intCast(connection.changes());
}

/// The waiting runs of this plugin's job taken back, all but one running now.
pub fn forget_waiting(
    connection: *db.Db,
    plugin: []const u8,
    name: []const u8,
    now_ms: i64,
) db.Error!void {
    std.debug.assert(plugin.len > 0 and name.len > 0);
    std.debug.assert(now_ms >= 0);

    var delete = try connection.prepare(
        "DELETE FROM job_queue WHERE plugin = ?1 AND name = ?2 AND state = 'waiting' AND " ++
            "claimed_until <= ?3",
    );
    defer delete.finalize();

    try delete.bind_text(1, plugin);
    try delete.bind_text(2, name);
    try delete.bind_int(3, now_ms);
    try delete.exec();
}

/// Whether a job of this plugin and name waits to run.
pub fn waiting_for(connection: *db.Db, plugin: []const u8, name: []const u8) db.Error!bool {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(name.len > 0);

    var select = try connection.prepare(
        "SELECT 1 FROM job_queue WHERE state = 'waiting' AND plugin = ?1 AND name = ?2 LIMIT 1",
    );
    defer select.finalize();

    try select.bind_text(1, plugin);
    try select.bind_text(2, name);

    return select.step();
}

/// The problem of the latest kept run of a plugin's job `name`, or of its later hooks on the
/// same event (`name#2`); empty when none failed.
pub fn last_problem(
    connection: *db.Db,
    arena: std.mem.Allocator,
    plugin: []const u8,
    name: []const u8,
) Error![]const u8 {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(name.len > 0);

    var select = try connection.prepare(
        "SELECT problem FROM job_queue WHERE plugin = ?1 AND (name = ?2 OR name LIKE ?2 || " ++
            "'#%') AND problem != '' ORDER BY id DESC LIMIT 1",
    );
    defer select.finalize();

    try select.bind_text(1, plugin);
    try select.bind_text(2, name);

    if (!try select.step()) {
        return "";
    }

    const Found = struct {
        problem: []const u8,
    };

    return (try select.read(Found, arena)).problem;
}

/// The waiting runs of a plugin's job for `input` taken back (`ctx.dequeue`), one running
/// now left to finish. Answers the runs of background work they reported to, to end them.
pub fn take_back(
    connection: *db.Db,
    arena: std.mem.Allocator,
    plugin: []const u8,
    name: []const u8,
    input: []const u8,
    now_ms: i64,
) Error![]const i64 {
    std.debug.assert(plugin.len > 0 and name.len > 0);
    std.debug.assert(input.len > 0);

    var select = try connection.prepare(
        "SELECT work FROM job_queue WHERE plugin = ?1 AND name = ?2 AND input = ?3 AND " ++
            "state = 'waiting' AND claimed_until <= ?4 AND work > 0",
    );
    defer select.finalize();

    try select.bind_text(1, plugin);
    try select.bind_text(2, name);
    try select.bind_text(3, input);
    try select.bind_int(4, now_ms);

    var works: std.ArrayList(i64) = .empty;

    while (try select.step()) {
        try works.append(arena, select.read_int());
    }

    var delete = try connection.prepare(
        "DELETE FROM job_queue WHERE plugin = ?1 AND name = ?2 AND input = ?3 AND " ++
            "state = 'waiting' AND claimed_until <= ?4",
    );
    defer delete.finalize();

    try delete.bind_text(1, plugin);
    try delete.bind_text(2, name);
    try delete.bind_text(3, input);
    try delete.bind_int(4, now_ms);
    try delete.exec();

    return works.items;
}

/// A job as the operator sees it, in the column order of `list`.
pub const Listed = struct {
    id: i64,
    plugin: []const u8,
    name: []const u8,
    input: []const u8,
    due_at: i64,
    attempts: i64,
    state: []const u8,
    problem: []const u8,
};

/// The jobs waiting and failed, soonest due first, up to `max`.
pub fn list(connection: *db.Db, arena: std.mem.Allocator, max: u32) Error![]const Listed {
    std.debug.assert(max > 0 and max <= 1000);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare(
        "SELECT id, plugin, name, input, due_at, attempts, state, problem FROM job_queue " ++
            "ORDER BY state = 'failed', due_at, id LIMIT ?1",
    );
    defer select.finalize();

    try select.bind_int(1, max);

    var rows: std.ArrayList(Listed) = .empty;

    while (try select.step()) {
        std.debug.assert(rows.items.len < max);
        try rows.append(arena, try select.read(Listed, arena));
    }

    return rows.items;
}

/// Where a page of the queue starts: past this job, in the order `list` reads them.
pub const Position = struct {
    failed: bool,
    due_at: i64,
    id: i64,
};

/// The jobs after `after` (from the first when null), in `list`'s order, at most `max`.
pub fn list_after(
    connection: *db.Db,
    arena: std.mem.Allocator,
    after: ?Position,
    max: u32,
) Error![]const Listed {
    std.debug.assert(max > 0 and max <= 1000);
    std.debug.assert(connection.transaction_depth <= 8);

    const from = after orelse return list(connection, arena, max);
    var select = try connection.prepare(
        "SELECT id, plugin, name, input, due_at, attempts, state, problem FROM job_queue " ++
            "WHERE (state = 'failed', due_at, id) > (?2, ?3, ?4) " ++
            "ORDER BY state = 'failed', due_at, id LIMIT ?1",
    );
    defer select.finalize();

    try select.bind_int(1, max);
    try select.bind_int(2, @intFromBool(from.failed));
    try select.bind_int(3, from.due_at);
    try select.bind_int(4, from.id);

    var rows: std.ArrayList(Listed) = .empty;

    while (try select.step()) {
        std.debug.assert(rows.items.len < max);
        try rows.append(arena, try select.read(Listed, arena));
    }

    return rows.items;
}

/// How many jobs wait to run, due or not: what only a running server takes on.
pub fn waiting_count(connection: *db.Db) db.Error!i64 {
    std.debug.assert(connection.transaction_depth <= 8);
    std.debug.assert(take_max > 0);

    var select = try connection.prepare(
        "SELECT COUNT(*) FROM job_queue WHERE state = 'waiting'",
    );
    defer select.finalize();

    if (!try select.step()) {
        return 0;
    }

    return select.read_int();
}

/// When the next waiting job is due; null when none waits.
pub fn next_due(connection: *db.Db) db.Error!?i64 {
    std.debug.assert(connection.transaction_depth <= 8);
    std.debug.assert(take_max > 0);

    var select = try connection.prepare(
        "SELECT due_at FROM job_queue WHERE state = 'waiting' ORDER BY due_at LIMIT 1",
    );
    defer select.finalize();

    if (!try select.step()) {
        return null;
    }

    return select.read_int();
}

test "jobs: claimed when due, held while claimed, retried, failed, done" {
    var fixture: db.testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const connection = &fixture.connection;

    try push(connection, .{
        .plugin = "shop",
        .name = "release_hold",
        .input = "{\"hold\":\"a\"}",
        .due_at_ms = 100,
        .now_ms = 1,
    });
    try push(connection, .{
        .plugin = "shop",
        .name = "release_hold",
        .input = "{\"hold\":\"b\"}",
        .due_at_ms = 500,
        .now_ms = 1,
    });

    try std.testing.expectEqual(100, (try next_due(connection)).?);
    try std.testing.expectEqual(0, (try claim(connection, arena, 99, 1000, 8)).len);

    const first = try claim(connection, arena, 100, 1000, 8);

    try std.testing.expectEqual(1, first.len);
    try std.testing.expectEqualStrings("{\"hold\":\"a\"}", first[0].input);
    try std.testing.expectEqual(0, (try claim(connection, arena, 150, 1000, 8)).len);

    try retry(connection, first[0].id, 2000, "busy");

    const second = try claim(connection, arena, 600, 1000, 8);

    try std.testing.expectEqual(1, second.len);
    try std.testing.expectEqualStrings("{\"hold\":\"b\"}", second[0].input);
    try done(connection, second[0].id);
    try std.testing.expectEqual(0, (try claim(connection, arena, 1999, 1000, 8)).len);

    const again = try claim(connection, arena, 2000, 1000, 8);

    try std.testing.expectEqual(1, again.len);
    try std.testing.expectEqual(1, again[0].attempts);

    try fail(connection, again[0].id, "gave up");
    try std.testing.expectEqual(null, try next_due(connection));
    try std.testing.expectEqual(0, (try claim(connection, arena, 9999, 1000, 8)).len);

    // Run again: waiting from now, its tries counted afresh; only a failed job.
    try std.testing.expect(try run_again(connection, again[0].id, 9999));
    try std.testing.expect(!try run_again(connection, again[0].id, 9999));
    try std.testing.expectEqual(0, (try claim(connection, arena, 9999, 1000, 8))[0].attempts);
}

test "jobs: a job with few runs waiting is taken before a long queue of another" {
    var fixture: db.testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const connection = &fixture.connection;

    const inputs = [_][]const u8{ "{\"n\":0}", "{\"n\":1}", "{\"n\":2}" };

    for (inputs, 0..) |input, index| {
        try push(connection, .{
            .plugin = "publr",
            .name = "media_import",
            .input = input,
            .due_at_ms = @intCast(10 + index),
            .now_ms = 1,
        });
    }

    try push(connection, .{
        .plugin = "publr",
        .name = "merge_diff",
        .input = "{}",
        .due_at_ms = 50,
        .now_ms = 1,
    });

    const first = try claim(connection, arena, 100, 1000, 1);

    try std.testing.expectEqual(1, first.len);
    try std.testing.expectEqualStrings("merge_diff", first[0].name);
    try done(connection, first[0].id);

    // Within one job, the oldest due first.
    const next = try claim(connection, arena, 100, 1000, 1);

    try std.testing.expectEqualStrings("media_import", next[0].name);
    try std.testing.expectEqualStrings(inputs[0], next[0].input);
}

test "jobs: failed runs cleared by id or by name, waiting ones never" {
    var fixture: db.testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const connection = &fixture.connection;
    const inputs = [_][]const u8{ "{\"n\":0}", "{\"n\":1}", "{\"n\":2}", "{\"n\":3}" };

    for (inputs) |input| {
        try push(connection, .{
            .plugin = "publr",
            .name = "media_import",
            .input = input,
            .due_at_ms = 10,
            .now_ms = 1,
        });
    }

    // Three fail for good; the fourth still waits.
    var first_failed: i64 = 0;

    for (0..3) |_| {
        const claimed = try claim(connection, arena, 100, 1000, 1);

        if (first_failed == 0) first_failed = claimed[0].id;
        try fail(connection, claimed[0].id, "gave up");
    }

    try std.testing.expectEqual(@as(u32, 1), try forget_failed(connection, first_failed, ""));
    try std.testing.expectEqual(@as(u32, 0), try forget_failed(connection, first_failed, ""));
    try std.testing.expectEqual(@as(u32, 0), try forget_failed(connection, 0, "merge_diff"));
    try std.testing.expectEqual(@as(u32, 2), try forget_failed(connection, 0, "media_import"));
    try std.testing.expectEqual(@as(i64, 1), try waiting_count(connection));
}
