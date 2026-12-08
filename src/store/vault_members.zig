//! Who holds each end-to-end vault a plugin opened (a chat's conversation, `instance`): one
//! row per member's key (one per browser they use), the vault's key wrapped for it. Only that
//! browser unwraps it; Publr keeps it as it came.
const std = @import("std");
const db = @import("../lib/db.zig");

/// Most members one vault holds.
pub const members_max: u32 = 200;

pub const Member = struct {
    user_id: []const u8,
    key_id: []const u8,
    wrapped: []const u8,
    added_by: []const u8,
    added_at: i64,
};

/// The vault's members, first added first.
pub fn of(
    connection: *db.Db,
    arena: std.mem.Allocator,
    vault: []const u8,
    instance: []const u8,
) db.Error![]const Member {
    std.debug.assert(vault.len > 0);
    std.debug.assert(instance.len > 0);

    var select = try connection.prepare(
        "SELECT user_id, key_id, wrapped, added_by, added_at FROM vault_members " ++
            "WHERE vault = ?1 AND instance = ?2 ORDER BY added_at, user_id, key_id LIMIT ?3",
    );
    defer select.finalize();

    try select.bind_text(1, vault);
    try select.bind_text(2, instance);
    try select.bind_int(3, members_max);

    var members: std.ArrayList(Member) = .empty;

    while (try select.step()) {
        members.append(arena, try select.read(Member, arena)) catch return error.OutOfMemory;
    }

    std.debug.assert(members.items.len <= members_max);

    return members.items;
}

/// Adds a member, or gives one their key wrapped again.
pub fn put(
    connection: *db.Db,
    vault: []const u8,
    instance: []const u8,
    member: Member,
) db.Error!void {
    std.debug.assert(vault.len > 0 and instance.len > 0);
    std.debug.assert(member.user_id.len > 0 and member.wrapped.len > 0);
    std.debug.assert(member.key_id.len > 0);

    var statement = try connection.prepare(
        "INSERT INTO vault_members (vault, instance, user_id, key_id, wrapped, added_by, " ++
            "added_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7) ON CONFLICT (vault, instance, " ++
            "user_id, key_id) DO NOTHING",
    );
    defer statement.finalize();

    try statement.bind_text(1, vault);
    try statement.bind_text(2, instance);
    try statement.bind_text(3, member.user_id);
    try statement.bind_text(4, member.key_id);
    try statement.bind_text(5, member.wrapped);
    try statement.bind_text(6, member.added_by);
    try statement.bind_int(7, member.added_at);
    try statement.exec();
}

/// Takes a member out; answers whether one was there.
pub fn remove(
    connection: *db.Db,
    vault: []const u8,
    instance: []const u8,
    user_id: []const u8,
) db.Error!bool {
    std.debug.assert(vault.len > 0 and instance.len > 0);
    std.debug.assert(user_id.len > 0);

    var statement = try connection.prepare(
        "DELETE FROM vault_members WHERE vault = ?1 AND instance = ?2 AND user_id = ?3",
    );
    defer statement.finalize();

    try statement.bind_text(1, vault);
    try statement.bind_text(2, instance);
    try statement.bind_text(3, user_id);
    try statement.exec();

    return connection.changes() > 0;
}

/// Drops every vault's key wrapped for one of a person's keys: the browser holding it is
/// forgotten.
pub fn drop_key(connection: *db.Db, user_id: []const u8, key_id: []const u8) db.Error!u32 {
    std.debug.assert(user_id.len > 0);
    std.debug.assert(key_id.len > 0);

    var statement = try connection.prepare(
        "DELETE FROM vault_members WHERE user_id = ?1 AND key_id = ?2",
    );
    defer statement.finalize();

    try statement.bind_text(1, user_id);
    try statement.bind_text(2, key_id);
    try statement.exec();

    return connection.changes();
}

/// A member of one vault, with the vault it is of.
pub const Held = struct {
    vault: []const u8,
    instance: []const u8,
    user_id: []const u8,
    added_by: []const u8,
    added_at: i64,
};

/// Every member of a page of vaults (`limit` vaults from `offset`, by vault and instance), the
/// first let in first within each.
pub fn page(
    connection: *db.Db,
    arena: std.mem.Allocator,
    offset: u32,
    limit: u32,
) db.Error![]const Held {
    std.debug.assert(limit > 0 and limit <= 200);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare(
        "SELECT m.vault, m.instance, m.user_id, m.added_by, min(m.added_at) AS added_at " ++
            "FROM vault_members m JOIN (SELECT DISTINCT vault, instance FROM vault_members " ++
            "ORDER BY vault, instance LIMIT ?1 OFFSET ?2) p ON p.vault = m.vault " ++
            "AND p.instance = m.instance GROUP BY m.vault, m.instance, m.user_id " ++
            "ORDER BY m.vault, m.instance, added_at, m.user_id",
    );
    defer select.finalize();

    try select.bind_int(1, limit);
    try select.bind_int(2, offset);

    var held: std.ArrayList(Held) = .empty;

    while (try select.step()) {
        held.append(arena, try select.read(Held, arena)) catch return error.OutOfMemory;
    }

    return held.items;
}

/// How many vaults have members.
pub fn count(connection: *db.Db, arena: std.mem.Allocator) db.Error!u32 {
    std.debug.assert(connection.transaction_depth <= 8);
    std.debug.assert(members_max > 0);

    var select = try connection.prepare(
        "SELECT count(*) AS total FROM (SELECT DISTINCT vault, instance FROM vault_members)",
    );
    defer select.finalize();

    _ = try select.step();

    const Row = struct {
        total: i64,
    };

    return @intCast((try select.read(Row, arena)).total);
}

/// The members of the vault opened for `instance`, whichever vault it is of.
pub fn of_instance(
    connection: *db.Db,
    arena: std.mem.Allocator,
    instance: []const u8,
) db.Error![]const Held {
    std.debug.assert(instance.len > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare(
        "SELECT vault, instance, user_id, added_by, min(added_at) AS added_at " ++
            "FROM vault_members WHERE instance = ?1 GROUP BY vault, user_id " ++
            "ORDER BY added_at, user_id LIMIT ?2",
    );
    defer select.finalize();

    try select.bind_text(1, instance);
    try select.bind_int(2, members_max);

    var held: std.ArrayList(Held) = .empty;

    while (try select.step()) {
        held.append(arena, try select.read(Held, arena)) catch return error.OutOfMemory;
    }

    return held.items;
}
