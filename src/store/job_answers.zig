//! The `job_answers` table: what an `.ephemeral` job answered someone waiting for it, by
//! ticket, until delivered.

const std = @import("std");
const db = @import("../lib/db.zig");

/// How long an answer stays once delivered, or once its time ran out: a page drawn again
/// meanwhile finds it.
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
    delivered_at: i64,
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

/// The answer under `ticket`; null when none was asked or it was cleared.
pub fn find(connection: *db.Db, arena: std.mem.Allocator, ticket: []const u8) db.Error!?Answer {
    std.debug.assert(ticket.len > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare(
        "SELECT state, answer, error, timeout_at, delivered_at FROM job_answers " ++
            "WHERE ticket = ?1",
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
            "WHERE ticket = ?1 AND state = 'pending'",
    );
    defer update.finalize();

    try update.bind_text(1, ticket);
    try update.bind_text(2, state);
    try update.bind_text(3, answer);
    try update.bind_text(4, why);
    try update.exec();
}

/// The first time a page drew what `ticket` answered.
pub fn delivered(connection: *db.Db, ticket: []const u8, now_ms: i64) db.Error!void {
    std.debug.assert(ticket.len > 0);
    std.debug.assert(now_ms > 0);

    var update = try connection.prepare(
        "UPDATE job_answers SET delivered_at = ?2 WHERE ticket = ?1 AND delivered_at = 0 " ++
            "AND state <> 'pending'",
    );
    defer update.finalize();

    try update.bind_text(1, ticket);
    try update.bind_int(2, now_ms);
    try update.exec();
}

/// Answers delivered, or past their time, longer than `kept_ms` ago: gone.
pub fn sweep(connection: *db.Db, now_ms: i64) db.Error!void {
    std.debug.assert(now_ms >= 0);
    std.debug.assert(kept_ms > 0);

    var delete = try connection.prepare(
        "DELETE FROM job_answers WHERE (delivered_at > 0 AND delivered_at + ?2 < ?1) " ++
            "OR timeout_at + ?2 < ?1",
    );
    defer delete.finalize();

    try delete.bind_int(1, now_ms);
    try delete.bind_int(2, kept_ms);
    try delete.exec();
}

test "an answer is asked once, settled once, and gone a minute after delivery" {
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
    try std.testing.expectEqualStrings("pending", (try find(connection, arena, "t1")).?.state);

    try answered(connection, "t1", "{\"price\":12}");
    // Settled once: a late failure does not overwrite it.
    try failed(connection, "t1", "Timed out");

    const found = (try find(connection, arena, "t1")).?;

    try std.testing.expectEqualStrings("answered", found.state);
    try std.testing.expectEqualStrings("{\"price\":12}", found.answer);

    try delivered(connection, "t1", 2_000);
    try sweep(connection, 2_000 + kept_ms - 1);
    try std.testing.expect(try find(connection, arena, "t1") != null);
    try sweep(connection, 2_000 + kept_ms + 1);
    try std.testing.expect(try find(connection, arena, "t1") == null);
}
