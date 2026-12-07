//! Each person's key pair for end-to-end vaults: the public half in clear, so others can
//! wrap a vault's key for them; the private half locked by their passkey (`credential`,
//! `salt`), which only their device opens. Publr never sees it open.
const std = @import("std");
const db = @import("../lib/db.zig");

pub const Key = struct {
    user_id: []const u8,
    public_key: []const u8,
    locked: []const u8,
    credential: []const u8,
    salt: []const u8,
    created_at: i64,
};

/// The person's key; null when they have made none.
pub fn of(connection: *db.Db, arena: std.mem.Allocator, user_id: []const u8) db.Error!?Key {
    std.debug.assert(user_id.len > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare(
        "SELECT user_id, public_key, locked, credential, salt, created_at FROM person_keys " ++
            "WHERE user_id = ?1",
    );
    defer select.finalize();

    try select.bind_text(1, user_id);

    if (!try select.step()) {
        return null;
    }

    return try select.read(Key, arena);
}

/// Keeps the person's key, in place of one they had.
pub fn put(connection: *db.Db, key: Key) db.Error!void {
    std.debug.assert(key.user_id.len > 0);
    std.debug.assert(key.public_key.len > 0 and key.locked.len > 0);

    var statement = try connection.prepare(
        "INSERT INTO person_keys (user_id, public_key, locked, credential, salt, created_at) " ++
            "VALUES (?1, ?2, ?3, ?4, ?5, ?6) ON CONFLICT (user_id) DO UPDATE SET " ++
            "public_key = ?2, locked = ?3, credential = ?4, salt = ?5, created_at = ?6",
    );
    defer statement.finalize();

    try statement.bind_text(1, key.user_id);
    try statement.bind_text(2, key.public_key);
    try statement.bind_text(3, key.locked);
    try statement.bind_text(4, key.credential);
    try statement.bind_text(5, key.salt);
    try statement.bind_int(6, key.created_at);
    try statement.exec();
}
