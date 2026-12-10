//! The `job_answers` table: what a job returned (its result), by ticket. One a template's
//! `call` waits on is kept a short while past its time: a page drawn again, or reloaded,
//! reads it without asking again; a hard refresh asks again. One code queued (its time 0) is
//! kept until the same job and input runs again.

const std = @import("std");
const db = @import("../lib/db.zig");

/// How long an answer stays once its job's time is up: the short while a reload reuses it.
pub const kept_ms: i64 = 60 * 1000;
/// What an answer keeps of why its job failed.
pub const error_len_max: u32 = 1024;

pub const Asked = struct {
    ticket: []const u8,
    plugin: []const u8,
    name: []const u8,
    now_ms: i64,
    timeout_at_ms: i64,
};

pub const Answer = struct {
    state: []const u8,
    answer: []const u8,
    @"error": []const u8,
    timeout_at: i64,
};

/// `asked` waiting for its job, unless it was asked already. Whether it is new: only then
/// is its job queued.
pub fn ask(connection: *db.Db, asked: Asked) db.Error!bool {
    std.debug.assert(asked.ticket.len > 0);
    std.debug.assert(asked.timeout_at_ms > asked.now_ms);

    var insert = try connection.prepare(
        "INSERT OR IGNORE INTO job_answers (ticket, plugin, name, state, asked_at, timeout_at) " ++
            "VALUES (?1, ?2, ?3, 'pending', ?4, ?5)",
    );
    defer insert.finalize();

    try insert.bind_text(1, asked.ticket);
    try insert.bind_text(2, asked.plugin);
    try insert.bind_text(3, asked.name);
    try insert.bind_int(4, asked.now_ms);
    try insert.bind_int(5, asked.timeout_at_ms);
    try insert.exec();

    return connection.changes() > 0;
}

/// A run code queued, its result waiting under `ticket` with no time limit: whatever the
/// ticket held before (an earlier run's result) is replaced.
pub fn begin(connection: *db.Db, asked: Asked) db.Error!void {
    std.debug.assert(asked.ticket.len > 0);
    std.debug.assert(asked.timeout_at_ms == 0);

    var upsert = try connection.prepare(
        "INSERT INTO job_answers (ticket, plugin, name, state, asked_at, timeout_at) " ++
            "VALUES (?1, ?2, ?3, 'pending', ?4, 0) ON CONFLICT (ticket) DO UPDATE SET " ++
            "state = 'pending', answer = '', error = '', asked_at = ?4, timeout_at = 0",
    );
    defer upsert.finalize();

    try upsert.bind_text(1, asked.ticket);
    try upsert.bind_text(2, asked.plugin);
    try upsert.bind_text(3, asked.name);
    try upsert.bind_int(4, asked.now_ms);
    try upsert.exec();
}

/// The waiting result under `ticket` let go: its run was taken back. A settled one stays.
pub fn drop_pending(connection: *db.Db, ticket: []const u8) db.Error!void {
    std.debug.assert(ticket.len > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var delete = try connection.prepare(
        "DELETE FROM job_answers WHERE ticket = ?1 AND state = 'pending'",
    );
    defer delete.finalize();

    try delete.bind_text(1, ticket);
    try delete.exec();
}

/// The answer under `ticket`; null when none was asked or it was cleared.
pub fn find(connection: *db.Db, arena: std.mem.Allocator, ticket: []const u8) db.Error!?Answer {
    // A caller's text: no row is kept under an empty key.
    if (ticket.len == 0) {
        return null;
    }

    std.debug.assert(ticket.len > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare(
        "SELECT state, answer, error, timeout_at FROM job_answers WHERE ticket = ?1",
    );
    defer select.finalize();

    try select.bind_text(1, ticket);

    if (!try select.step()) {
        return null;
    }

    return try select.read(Answer, arena);
}

/// The job answered `answer` (JSON).
pub fn answered(connection: *db.Db, ticket: []const u8, answer: []const u8) db.Error!void {
    std.debug.assert(ticket.len > 0);
    std.debug.assert(answer.len > 0);

    try settle(connection, ticket, "answered", answer, "");
}

/// The job failed for good, or its time ran out.
pub fn failed(connection: *db.Db, ticket: []const u8, why: []const u8) db.Error!void {
    std.debug.assert(ticket.len > 0);
    std.debug.assert(why.len > 0);

    try settle(connection, ticket, "failed", "", why[0..@min(why.len, error_len_max)]);
}

fn settle(
    connection: *db.Db,
    ticket: []const u8,
    state: []const u8,
    answer: []const u8,
    why: []const u8,
) db.Error!void {
    std.debug.assert(state.len > 0);

    var update = try connection.prepare(
        "UPDATE job_answers SET state = ?2, answer = ?3, error = ?4 " ++
            "WHERE ticket = ?1 AND (state = 'pending' OR timeout_at = 0)",
    );
    defer update.finalize();

    try update.bind_text(1, ticket);
    try update.bind_text(2, state);
    try update.bind_text(3, answer);
    try update.bind_text(4, why);
    try update.exec();
}

/// A settled answer let go, so the next ask runs the job again (a hard refresh). One still
/// pending stays: its run is under way.
pub fn forget(connection: *db.Db, ticket: []const u8) db.Error!void {
    std.debug.assert(ticket.len > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var delete = try connection.prepare(
        "DELETE FROM job_answers WHERE ticket = ?1 AND state <> 'pending'",
    );
    defer delete.finalize();

    try delete.bind_text(1, ticket);
    try delete.exec();
}

/// Answers whose job's time ran out more than `kept_ms` ago: gone. One code queued has no
/// time and stays.
pub fn sweep(connection: *db.Db, now_ms: i64) db.Error!void {
    std.debug.assert(now_ms >= 0);
    std.debug.assert(kept_ms > 0);

    var delete = try connection.prepare(
        "DELETE FROM job_answers WHERE timeout_at > 0 AND timeout_at + ?2 < ?1",
    );
    defer delete.finalize();

    try delete.bind_int(1, now_ms);
    try delete.bind_int(2, kept_ms);
    try delete.exec();
}

test "an answer is asked once, settled once, kept a short while, and let go on asking" {
    var fixture: db.testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const connection = &fixture.connection;
    const asked: Asked = .{
        .ticket = "t1",
        .plugin = "courier",
        .name = "rates",
        .now_ms = 1_000,
        .timeout_at_ms = 31_000,
    };

    try std.testing.expect(try ask(connection, asked));
    try std.testing.expect(!try ask(connection, asked));
    // Still pending: a hard refresh leaves the run under way.
    try forget(connection, "t1");
    try std.testing.expectEqualStrings("pending", (try find(connection, arena, "t1")).?.state);

    try answered(connection, "t1", "{\"price\":12}");
    // Settled once: a late failure does not overwrite it.
    try failed(connection, "t1", "Timed out");

    const found = (try find(connection, arena, "t1")).?;

    try std.testing.expectEqualStrings("answered", found.state);
    try std.testing.expectEqualStrings("{\"price\":12}", found.answer);

    try sweep(connection, 31_000 + kept_ms - 1);
    try std.testing.expect(try find(connection, arena, "t1") != null);
    try forget(connection, "t1");
    try std.testing.expect(try find(connection, arena, "t1") == null);

    _ = try ask(connection, asked);
    try sweep(connection, 31_000 + kept_ms + 1);
    try std.testing.expect(try find(connection, arena, "t1") == null);
}
