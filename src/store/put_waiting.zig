//! The units a write put with `more` (`project.put`), waiting to land with its last call: a
//! table of the connection's own (`TEMP`), written inside the write's transaction, so a
//! write that fails takes its rows with it.
const std = @import("std");
const db = @import("../lib/db.zig");

pub const Error = db.Error;

/// One unit waiting: its order, its id, and what it was before it was put.
pub const Waiting = struct {
    order: i64,
    id: []const u8,
    /// What the unit was, as `project.put` keeps it.
    before: []const u8,
};

fn made(connection: *db.Db) Error!void {
    std.debug.assert(connection.transaction_depth >= 1);

    try connection.exec(
        "CREATE TEMP TABLE IF NOT EXISTS put_waiting (n INTEGER PRIMARY KEY, " ++
            "id TEXT NOT NULL, before TEXT NOT NULL)",
    );
}

/// `id` waits to land, `before` what it was.
pub fn keep(connection: *db.Db, id: []const u8, before: []const u8) Error!void {
    std.debug.assert(id.len > 0);
    std.debug.assert(before.len > 0);

    try made(connection);

    var insert = try connection.prepare("INSERT INTO put_waiting (id, before) VALUES (?1, ?2)");
    defer insert.finalize();

    try insert.bind_text(1, id);
    try insert.bind_text(2, before);
    try insert.exec();
}

/// The unit waiting after `after` in the order they were put; null for none.
pub fn next_after(connection: *db.Db, arena: std.mem.Allocator, after: i64) Error!?Waiting {
    std.debug.assert(after >= 0);

    try made(connection);

    var select = try connection.prepare(
        "SELECT n AS \"order\", id, before FROM put_waiting WHERE n > ?1 ORDER BY n LIMIT 1",
    );
    defer select.finalize();

    try select.bind_int(1, after);

    if (!try select.step()) {
        return null;
    }

    const row = try select.read(Waiting, arena);

    std.debug.assert(row.order > after);

    return row;
}

/// None waits any more: every one landed.
pub fn clear(connection: *db.Db) Error!void {
    std.debug.assert(connection.transaction_depth >= 1);

    try made(connection);
    try connection.exec("DELETE FROM put_waiting");
}

/// Whether any unit still waits: false where the connection never made the table.
pub fn any(connection: *db.Db) Error!bool {
    std.debug.assert(connection.transaction_depth >= 1);

    var table = try connection.prepare(
        "SELECT 1 FROM sqlite_temp_master WHERE type = 'table' AND name = 'put_waiting'",
    );
    defer table.finalize();

    if (!try table.step()) {
        return false;
    }

    var select = try connection.prepare("SELECT 1 FROM put_waiting LIMIT 1");
    defer select.finalize();

    return select.step();
}
