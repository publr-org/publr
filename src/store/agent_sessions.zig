//! Agent sessions: each agent window that asked its person something, and the mode its
//! person chose for it (`model/agent_session.zig`).
const std = @import("std");
const db = @import("../lib/db.zig");

/// Sessions answered at once, at most.
pub const sessions_max: u32 = 50;

/// One row of `agent_sessions`. Field order is the column order of `select_session`.
pub const Session = struct {
    id: []const u8,
    user_id: []const u8,
    device_id: []const u8,
    device_name: []const u8,
    /// Empty while its person has not chosen.
    mode: []const u8,
    started_at: i64,
    chosen_by: []const u8,
    chosen_at: i64,
};

const select_session = "SELECT id, user_id, device_id, device_name, mode, started_at, " ++
    "chosen_by, chosen_at FROM agent_sessions";

pub fn get(connection: *db.Db, arena: std.mem.Allocator, id: []const u8) db.Error!?Session {
    std.debug.assert(connection.transaction_depth <= 8);

    // A caller's text: no row is kept under an empty key.
    if (id.len == 0) {
        return null;
    }

    var select = try connection.prepare(select_session ++ " WHERE id = ?1");
    defer select.finalize();

    try select.bind_text(1, id);

    if (!try select.step()) {
        return null;
    }

    return try select.read(Session, arena);
}

pub const New = struct {
    id: []const u8,
    user_id: []const u8,
    device_id: []const u8,
    device_name: []const u8,
};

/// The session kept, its mode not chosen yet, unless it is kept already.
pub fn keep(connection: *db.Db, new: New, now_ms: i64) db.Error!void {
    std.debug.assert(new.id.len > 0);
    std.debug.assert(new.device_id.len > 0);

    var insert = try connection.prepare(
        "INSERT INTO agent_sessions (id, user_id, device_id, device_name, mode, started_at, " ++
            "chosen_by, chosen_at) VALUES (?1, ?2, ?3, ?4, '', ?5, '', 0) " ++
            "ON CONFLICT (id) DO NOTHING",
    );
    defer insert.finalize();

    try insert.bind_text(1, new.id);
    try insert.bind_text(2, new.user_id);
    try insert.bind_text(3, new.device_id);
    try insert.bind_text(4, new.device_name);
    try insert.bind_int(5, now_ms);
    try insert.exec();
}

/// The session's mode, as `by` chose it.
pub fn choose(
    connection: *db.Db,
    id: []const u8,
    mode: []const u8,
    by: []const u8,
    now_ms: i64,
) db.Error!void {
    std.debug.assert(id.len > 0);
    std.debug.assert(mode.len > 0 and by.len > 0);

    var update = try connection.prepare("UPDATE agent_sessions SET mode = ?2, chosen_by = ?3, " ++
        "chosen_at = ?4 WHERE id = ?1");
    defer update.finalize();

    try update.bind_text(1, id);
    try update.bind_text(2, mode);
    try update.bind_text(3, by);
    try update.bind_int(4, now_ms);
    try update.exec();
}

/// A page of the person's sessions, newest first.
pub fn list_by_user(
    connection: *db.Db,
    arena: std.mem.Allocator,
    user_id: []const u8,
    offset: u32,
    limit: u32,
) db.Error![]Session {
    std.debug.assert(user_id.len > 0);
    std.debug.assert(limit > 0 and limit <= sessions_max);

    var select = try connection.prepare(select_session ++
        " WHERE user_id = ?1 ORDER BY started_at DESC, id DESC LIMIT ?2 OFFSET ?3");
    defer select.finalize();

    try select.bind_text(1, user_id);
    try select.bind_int(2, limit);
    try select.bind_int(3, offset);

    var rows: std.ArrayList(Session) = .empty;

    while (try select.step()) {
        rows.append(arena, try select.read(Session, arena)) catch return error.OutOfMemory;
    }

    return rows.items;
}

pub fn count_by_user(connection: *db.Db, user_id: []const u8) db.Error!u32 {
    std.debug.assert(user_id.len > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare("SELECT count(*) FROM agent_sessions WHERE user_id = ?1");
    defer select.finalize();

    try select.bind_text(1, user_id);
    std.debug.assert(try select.step());

    return @intCast(select.read_int());
}
