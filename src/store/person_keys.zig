//! Each person's key pairs for end-to-end vaults, one per browser they use (each address a
//! browser keeps apart counts: the admin and the site are two): the public half in clear, so
//! others can wrap a vault's key for it, named by `key_id` (the first 16 bytes of the
//! public key's SHA-256, hex). The private half stays in that browser; Publr never sees it.
const std = @import("std");
const db = @import("../lib/db.zig");

/// Most keys one person has: one per browser they use.
pub const keys_max: u32 = 32;

pub const Key = struct {
    user_id: []const u8,
    key_id: []const u8,
    public_key: []const u8,
    locked: []const u8,
    credential: []const u8,
    salt: []const u8,
    created_at: i64,
};

const columns = "user_id, key_id, public_key, locked, credential, salt, created_at";

/// The person's keys, oldest first; none when they have made none.
pub fn of(
    connection: *db.Db,
    arena: std.mem.Allocator,
    user_id: []const u8,
) db.Error![]const Key {
    std.debug.assert(user_id.len > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare("SELECT " ++ columns ++ " FROM person_keys " ++
        "WHERE user_id = ?1 ORDER BY created_at, key_id LIMIT ?2");
    defer select.finalize();

    try select.bind_text(1, user_id);
    try select.bind_int(2, keys_max);

    var keys: std.ArrayList(Key) = .empty;

    while (try select.step()) {
        keys.append(arena, try select.read(Key, arena)) catch return error.OutOfMemory;
    }

    std.debug.assert(keys.items.len <= keys_max);

    return keys.items;
}

/// One of the person's keys; null when they have none by that id.
pub fn one(
    connection: *db.Db,
    arena: std.mem.Allocator,
    user_id: []const u8,
    key_id: []const u8,
) db.Error!?Key {
    std.debug.assert(user_id.len > 0);
    std.debug.assert(key_id.len > 0);

    var select = try connection.prepare("SELECT " ++ columns ++ " FROM person_keys " ++
        "WHERE user_id = ?1 AND key_id = ?2");
    defer select.finalize();

    try select.bind_text(1, user_id);
    try select.bind_text(2, key_id);

    if (!try select.step()) {
        return null;
    }

    return try select.read(Key, arena);
}

/// Keeps a key beside the person's others; the same key again is kept once.
pub fn put(connection: *db.Db, key: Key) db.Error!void {
    std.debug.assert(key.user_id.len > 0 and key.key_id.len > 0);
    std.debug.assert(key.public_key.len > 0 and key.locked.len > 0);

    var statement = try connection.prepare(
        "INSERT INTO person_keys (" ++ columns ++ ") VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7) " ++
            "ON CONFLICT (user_id, key_id) DO NOTHING",
    );
    defer statement.finalize();

    try statement.bind_text(1, key.user_id);
    try statement.bind_text(2, key.key_id);
    try statement.bind_text(3, key.public_key);
    try statement.bind_text(4, key.locked);
    try statement.bind_text(5, key.credential);
    try statement.bind_text(6, key.salt);
    try statement.bind_int(7, key.created_at);
    try statement.exec();
}

/// How many keys the person has.
pub fn count(connection: *db.Db, user_id: []const u8) db.Error!u32 {
    std.debug.assert(user_id.len > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare("SELECT count(*) FROM person_keys WHERE user_id = ?1");
    defer select.finalize();

    try select.bind_text(1, user_id);

    std.debug.assert(try select.step());

    return @intCast(select.read_int());
}

/// Forgets one of the person's keys, the oldest when they have too many browsers.
pub fn forget(connection: *db.Db, user_id: []const u8, key_id: []const u8) db.Error!void {
    std.debug.assert(user_id.len > 0);
    std.debug.assert(key_id.len > 0);

    var statement = try connection.prepare(
        "DELETE FROM person_keys WHERE user_id = ?1 AND key_id = ?2",
    );
    defer statement.finalize();

    try statement.bind_text(1, user_id);
    try statement.bind_text(2, key_id);
    try statement.exec();
}
