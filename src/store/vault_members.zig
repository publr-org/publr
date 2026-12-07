//! Who holds each end-to-end vault a plugin opened (a chat's conversation, `instance`): one
//! row per member, the vault's key wrapped for their public key. Only a member's device
//! unwraps it; Publr keeps it as it came.
const std = @import("std");
const db = @import("../lib/db.zig");

/// Most members one vault holds.
pub const members_max: u32 = 200;

pub const Member = struct {
    user_id: []const u8,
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
        "SELECT user_id, wrapped, added_by, added_at FROM vault_members " ++
            "WHERE vault = ?1 AND instance = ?2 ORDER BY added_at, user_id LIMIT ?3",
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

    var statement = try connection.prepare(
        "INSERT INTO vault_members (vault, instance, user_id, wrapped, added_by, added_at) " ++
            "VALUES (?1, ?2, ?3, ?4, ?5, ?6) ON CONFLICT (vault, instance, user_id) " ++
            "DO UPDATE SET wrapped = ?4, added_by = ?5, added_at = ?6",
    );
    defer statement.finalize();

    try statement.bind_text(1, vault);
    try statement.bind_text(2, instance);
    try statement.bind_text(3, member.user_id);
    try statement.bind_text(4, member.wrapped);
    try statement.bind_text(5, member.added_by);
    try statement.bind_int(6, member.added_at);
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

/// Drops every key wrapped for a person: their key pair changed, so none opens any more.
pub fn drop_person(connection: *db.Db, user_id: []const u8) db.Error!u32 {
    std.debug.assert(user_id.len > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var statement = try connection.prepare("DELETE FROM vault_members WHERE user_id = ?1");
    defer statement.finalize();

    try statement.bind_text(1, user_id);
    try statement.exec();

    return connection.changes();
}
