//! Background work (`background_work`): each run of work done away from a request (pages
//! rebuilt after a change, a plugin's import), with what started it, how far it got, and
//! the items that failed (`background_work_failures`). The admin's notifications list the
//! latest; Settings › Background work keeps them all.
const std = @import("std");
const db = @import("../lib/db.zig");

pub const Error = db.Error || error{OutOfMemory};

pub const label_len_max: u32 = 120;
pub const cause_len_max: u32 = 200;
pub const reason_len_max: u32 = 500;
pub const item_len_max: u32 = 500;
/// The failures one run keeps; more are counted, not listed.
pub const failures_kept_max: u32 = 200;
pub const list_max: u32 = 100;
/// How many finished runs are kept; older ones are forgotten as new ones start.
pub const kept_max: u32 = 1000;

/// `stopped`: ended before its last item, as newer work took its place (a template edited
/// again while its pages were being written): nothing failed.
pub const State = enum { running, done, failed, stopped };

pub const Run = struct {
    id: i64,
    label: []const u8,
    cause: []const u8,
    /// The plugin that runs it; empty for core.
    owner: []const u8,
    /// Whom its notification is for: the person who started it; empty, administrators.
    for_person: []const u8,
    state: []const u8,
    done: i64,
    total: i64,
    failed: i64,
    started_at: i64,
    updated_at: i64,
    finished_at: i64,
};

pub const Failure = struct {
    item: []const u8,
    reason: []const u8,
};

const columns = "id, label, cause, owner, for_person, state, done, total, failed, started_at, " ++
    "updated_at, finished_at";

pub const Started = struct {
    label: []const u8,
    cause: []const u8,
    owner: []const u8,
    for_person: []const u8 = "",
    total: u32,
    now_ms: i64,
};

/// A run begun; answers its id. The oldest finished runs past `kept_max` are forgotten.
pub fn start(connection: *db.Db, run: Started) db.Error!i64 {
    std.debug.assert(run.label.len > 0 and run.label.len <= label_len_max);
    std.debug.assert(run.cause.len <= cause_len_max);

    var insert = try connection.prepare(
        "INSERT INTO background_work (label, cause, owner, for_person, state, total, " ++
            "started_at, updated_at) VALUES (?1, ?2, ?3, ?6, 'running', ?4, ?5, ?5) RETURNING id",
    );
    defer insert.finalize();

    try insert.bind_text(1, run.label);
    try insert.bind_text(2, run.cause);
    try insert.bind_text(3, run.owner);
    try insert.bind_int(4, run.total);
    try insert.bind_int(5, run.now_ms);
    try insert.bind_text(6, run.for_person);

    if (!try insert.step()) {
        return error.Sqlite;
    }

    const id = insert.read_int();

    var forget = try connection.prepare(
        "DELETE FROM background_work WHERE state != 'running' AND id <= " ++
            "(SELECT id FROM background_work ORDER BY id DESC LIMIT 1 OFFSET ?1)",
    );
    defer forget.finalize();

    try forget.bind_int(1, kept_max);
    try forget.exec();

    return id;
}

/// How far a running run got: `done` of `total` (a total of 0 leaves it as it was).
pub fn step(
    connection: *db.Db,
    id: i64,
    done: u32,
    total: u32,
    now_ms: i64,
) db.Error!void {
    std.debug.assert(id > 0);
    std.debug.assert(total == 0 or done <= total);

    var update = try connection.prepare(
        "UPDATE background_work SET done = ?2, total = CASE WHEN ?3 > 0 THEN ?3 ELSE total " ++
            "END, updated_at = ?4 WHERE id = ?1 AND state = 'running'",
    );
    defer update.finalize();

    try update.bind_int(1, id);
    try update.bind_int(2, done);
    try update.bind_int(3, total);
    try update.bind_int(4, now_ms);
    try update.exec();
}

/// An item of a running run that failed, and why: counted, and kept up to
/// `failures_kept_max`.
pub fn fail_item(
    connection: *db.Db,
    id: i64,
    item: []const u8,
    reason: []const u8,
) db.Error!void {
    std.debug.assert(id > 0);
    std.debug.assert(item.len > 0);

    var count = try connection.prepare(
        "UPDATE background_work SET failed = failed + 1 WHERE id = ?1",
    );
    defer count.finalize();

    try count.bind_int(1, id);
    try count.exec();

    var insert = try connection.prepare(
        "INSERT INTO background_work_failures (work, item, reason) SELECT ?1, ?2, ?3 " ++
            "WHERE (SELECT COUNT(*) FROM background_work_failures WHERE work = ?1) < ?4",
    );
    defer insert.finalize();

    try insert.bind_int(1, id);
    try insert.bind_text(2, item[0..@min(item.len, item_len_max)]);
    try insert.bind_text(3, reason[0..@min(reason.len, reason_len_max)]);
    try insert.bind_int(4, failures_kept_max);
    try insert.exec();
}

/// Core's runs labelled `label` still running, ended as stopped: the process running them
/// ended without saying so. How many.
pub fn stop_left(connection: *db.Db, label: []const u8, now_ms: i64) db.Error!u32 {
    std.debug.assert(label.len > 0);
    std.debug.assert(now_ms >= 0);

    var update = try connection.prepare(
        "UPDATE background_work SET state = 'stopped', finished_at = ?2, updated_at = ?2 " ++
            "WHERE state = 'running' AND owner = '' AND label = ?1",
    );
    defer update.finalize();

    try update.bind_text(1, label);
    try update.bind_int(2, now_ms);
    try update.exec();

    return connection.changes();
}

/// The plugin `owner`'s runs still running, ended as stopped: it was turned off or removed.
/// How many.
pub fn stop_owned(connection: *db.Db, owner: []const u8, now_ms: i64) db.Error!u32 {
    std.debug.assert(owner.len > 0);
    std.debug.assert(now_ms >= 0);

    var update = try connection.prepare(
        "UPDATE background_work SET state = 'stopped', finished_at = ?2, updated_at = ?2 " ++
            "WHERE state = 'running' AND owner = ?1",
    );
    defer update.finalize();

    try update.bind_text(1, owner);
    try update.bind_int(2, now_ms);
    try update.exec();

    return connection.changes();
}

/// A run ended: `done`; `failed` when it stopped short or any item failed; `stopped` when
/// newer work took its place, whatever failed before.
pub fn finish(connection: *db.Db, id: i64, state: State, now_ms: i64) db.Error!void {
    std.debug.assert(id > 0);
    std.debug.assert(state != .running);

    var update = try connection.prepare(
        "UPDATE background_work SET state = CASE WHEN ?2 = 'stopped' THEN ?2 " ++
            "WHEN failed > 0 THEN 'failed' ELSE ?2 END, " ++
            "finished_at = ?3, updated_at = ?3 WHERE id = ?1 AND state = 'running'",
    );
    defer update.finalize();

    try update.bind_int(1, id);
    try update.bind_text(2, @tagName(state));
    try update.bind_int(3, now_ms);
    try update.exec();
}

pub fn get(connection: *db.Db, arena: std.mem.Allocator, id: i64) Error!?Run {
    std.debug.assert(id > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare(
        "SELECT " ++ columns ++ " FROM background_work WHERE id = ?1",
    );
    defer select.finalize();

    try select.bind_int(1, id);

    if (!try select.step()) {
        return null;
    }

    return try select.read(Run, arena);
}

/// The newest runs first, those before `before` (an id; 0 for the newest).
pub fn list(
    connection: *db.Db,
    arena: std.mem.Allocator,
    before: i64,
    limit: u32,
) Error![]const Run {
    std.debug.assert(limit > 0 and limit <= list_max);
    std.debug.assert(before >= 0);

    var select = try connection.prepare(
        "SELECT " ++ columns ++ " FROM background_work WHERE ?1 = 0 OR id < ?1 " ++
            "ORDER BY id DESC LIMIT ?2",
    );
    defer select.finalize();

    try select.bind_int(1, before);
    try select.bind_int(2, limit);

    return read_all(&select, arena);
}

/// The newest runs one person's notifications show: those they started, and, for an
/// administrator, those nobody started (`for_person` empty).
pub fn list_for(
    connection: *db.Db,
    arena: std.mem.Allocator,
    person: []const u8,
    administrator: bool,
    limit: u32,
) Error![]const Run {
    std.debug.assert(limit > 0 and limit <= list_max);
    std.debug.assert(person.len > 0);

    var select = try connection.prepare(
        "SELECT " ++ columns ++ " FROM background_work WHERE for_person = ?1 OR " ++
            "(?2 = 1 AND for_person = '') ORDER BY id DESC LIMIT ?3",
    );
    defer select.finalize();

    try select.bind_text(1, person);
    try select.bind_int(2, @intFromBool(administrator));
    try select.bind_int(3, limit);

    return read_all(&select, arena);
}

pub fn failures(
    connection: *db.Db,
    arena: std.mem.Allocator,
    id: i64,
) Error![]const Failure {
    std.debug.assert(id > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare(
        "SELECT item, reason FROM background_work_failures WHERE work = ?1 ORDER BY rowid",
    );
    defer select.finalize();

    try select.bind_int(1, id);

    var found: std.ArrayList(Failure) = .empty;

    while (try select.step()) {
        try found.append(arena, try select.read(Failure, arena));
    }

    return found.items;
}

/// Every row the statement answers, as runs; at most `list_max` and a few more.
fn read_all(select: *db.Statement, arena: std.mem.Allocator) Error![]const Run {
    var found: std.ArrayList(Run) = .empty;

    while (try select.step()) {
        std.debug.assert(found.items.len <= list_max);
        try found.append(arena, try select.read(Run, arena));
    }

    return found.items;
}
