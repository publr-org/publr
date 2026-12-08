//! Roles holding end-to-end vaults. A role has a key pair of its own (`role_keys`): the
//! public half in clear, so anyone's browser seals a vault's key for the role; the private
//! half wrapped for each person holding the role (`role_key_holders`), by their own public
//! key. A vault's key wrapped for a role (`vault_roles`) keeps the fingerprint of the
//! vault's key (`holder`), which finds the vault from a record sealed with it. Publr keeps
//! them as they came and opens none.
const std = @import("std");
const db = @import("../lib/db.zig");
const role = @import("../model/role.zig");

/// Most people one role's waiting list answers at a time.
pub const waiting_max: u32 = 200;
/// Most roles one vault is wrapped for.
pub const roles_max: u32 = 16;

pub const RoleKey = struct {
    role: []const u8,
    public_key: []const u8,
    made_by: []const u8,
    made_at: i64,
};

/// Most roles every vault on a site names together.
pub const named_max: u32 = 64;

/// Every role an end-to-end vault on the site names (`.visibility`), once each, read from
/// the types' stored definitions without parsing them.
pub fn named(connection: *db.Db, arena: std.mem.Allocator) db.Error![]const []const u8 {
    std.debug.assert(connection.transaction_depth <= 8);
    std.debug.assert(named_max > 0);

    var select = try connection.prepare(
        "SELECT DISTINCT r.value AS role FROM content_types t, " ++
            "json_each(t.definition, '$.vault.visibility.roles') r " ++
            "WHERE json_extract(t.definition, '$.vault.encrypted') = 'end_to_end' " ++
            "AND coalesce(json_extract(t.definition, '$.vault.visibility.plugin_only'), 0) = 0 " ++
            "ORDER BY r.value LIMIT ?1",
    );
    defer select.finalize();

    try select.bind_int(1, named_max);

    var names: std.ArrayList([]const u8) = .empty;

    while (try select.step()) {
        const row = try select.read(struct {
            role: []const u8,
        }, arena);

        names.append(arena, row.role) catch return error.OutOfMemory;
    }

    std.debug.assert(names.items.len <= named_max);

    return names.items;
}

/// The role's key; null when nobody holding it has made one yet.
pub fn key_of(connection: *db.Db, arena: std.mem.Allocator, name: []const u8) db.Error!?RoleKey {
    std.debug.assert(name.len > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare(
        "SELECT role, public_key, made_by, made_at FROM role_keys WHERE role = ?1",
    );
    defer select.finalize();

    try select.bind_text(1, name);

    if (!try select.step()) {
        return null;
    }

    return try select.read(RoleKey, arena);
}

/// Keeps a role's first key; false when it already has one.
pub fn make(connection: *db.Db, key: RoleKey) db.Error!bool {
    std.debug.assert(key.role.len > 0 and key.public_key.len > 0);
    std.debug.assert(key.made_by.len > 0);

    var statement = try connection.prepare(
        "INSERT OR IGNORE INTO role_keys (role, public_key, made_by, made_at) " ++
            "VALUES (?1, ?2, ?3, ?4)",
    );
    defer statement.finalize();

    try statement.bind_text(1, key.role);
    try statement.bind_text(2, key.public_key);
    try statement.bind_text(3, key.made_by);
    try statement.bind_int(4, key.made_at);
    try statement.exec();

    return connection.changes() > 0;
}

/// How many people hold a copy of the role's key.
pub fn copies(connection: *db.Db, name: []const u8) db.Error!u32 {
    std.debug.assert(name.len > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare("SELECT count(*) FROM role_key_holders WHERE role = ?1");
    defer select.finalize();

    try select.bind_text(1, name);

    std.debug.assert(try select.step());

    return @intCast(select.read_int());
}

/// Puts a new key in place of a role's old one, which nobody holds a copy of any more.
pub fn replace(connection: *db.Db, key: RoleKey) db.Error!void {
    std.debug.assert(key.role.len > 0 and key.public_key.len > 0);
    std.debug.assert(key.made_by.len > 0);

    var statement = try connection.prepare(
        "UPDATE role_keys SET public_key = ?2, made_by = ?3, made_at = ?4 WHERE role = ?1",
    );
    defer statement.finalize();

    try statement.bind_text(1, key.role);
    try statement.bind_text(2, key.public_key);
    try statement.bind_text(3, key.made_by);
    try statement.bind_int(4, key.made_at);
    try statement.exec();
}

/// The role's private key wrapped for `user_id`; null when they hold no copy.
pub fn wrapped_for(
    connection: *db.Db,
    arena: std.mem.Allocator,
    name: []const u8,
    user_id: []const u8,
) db.Error!?[]const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(user_id.len > 0);

    var select = try connection.prepare(
        "SELECT wrapped FROM role_key_holders WHERE role = ?1 AND user_id = ?2",
    );
    defer select.finalize();

    try select.bind_text(1, name);
    try select.bind_text(2, user_id);

    if (!try select.step()) {
        return null;
    }

    const row = try select.read(struct {
        wrapped: []const u8,
    }, arena);

    return row.wrapped;
}

/// Gives `user_id` the role's private key, wrapped for their public key.
pub fn hold(
    connection: *db.Db,
    name: []const u8,
    user_id: []const u8,
    wrapped: []const u8,
    by: []const u8,
    at: i64,
) db.Error!void {
    std.debug.assert(name.len > 0 and user_id.len > 0);
    std.debug.assert(wrapped.len > 0 and by.len > 0);

    var statement = try connection.prepare(
        "INSERT INTO role_key_holders (role, user_id, wrapped, added_by, added_at) " ++
            "VALUES (?1, ?2, ?3, ?4, ?5) ON CONFLICT (role, user_id) " ++
            "DO UPDATE SET wrapped = ?3, added_by = ?4, added_at = ?5",
    );
    defer statement.finalize();

    try statement.bind_text(1, name);
    try statement.bind_text(2, user_id);
    try statement.bind_text(3, wrapped);
    try statement.bind_text(4, by);
    try statement.bind_int(5, at);
    try statement.exec();
}

/// Drops every role key wrapped for a person: their key pair changed, so none opens.
pub fn drop_person(connection: *db.Db, user_id: []const u8) db.Error!u32 {
    std.debug.assert(user_id.len > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var statement = try connection.prepare("DELETE FROM role_key_holders WHERE user_id = ?1");
    defer statement.finalize();

    try statement.bind_text(1, user_id);
    try statement.exec();

    return connection.changes();
}

/// Someone holding a role, with a key of their own, who has no copy of the role's key yet.
pub const Waiting = struct {
    user_id: []const u8,
    public_key: []const u8,
};

/// Who holds the role `name` (administrators with them), has made their own key and holds
/// no copy of the role's key: those a holder's browser lets in next.
pub fn waiting(
    connection: *db.Db,
    arena: std.mem.Allocator,
    name: []const u8,
) db.Error![]const Waiting {
    std.debug.assert(name.len > 0);
    std.debug.assert(waiting_max > 0);

    var select = try connection.prepare(
        "SELECT DISTINCT r.user_id, k.public_key FROM user_roles r " ++
            "JOIN person_keys k ON k.user_id = r.user_id " ++
            "WHERE r.role IN (?1, ?2) AND NOT EXISTS (SELECT 1 FROM role_key_holders h " ++
            "WHERE h.role = ?1 AND h.user_id = r.user_id) ORDER BY r.user_id LIMIT ?3",
    );
    defer select.finalize();

    try select.bind_text(1, name);
    try select.bind_text(2, role.admin);
    try select.bind_int(3, waiting_max);

    var found: std.ArrayList(Waiting) = .empty;

    while (try select.step()) {
        found.append(arena, try select.read(Waiting, arena)) catch return error.OutOfMemory;
    }

    std.debug.assert(found.items.len <= waiting_max);

    return found.items;
}

/// A vault's key wrapped for one role.
pub const VaultRole = struct {
    vault: []const u8,
    instance: []const u8,
    role: []const u8,
    wrapped: []const u8,
    holder: []const u8,
    added_by: []const u8,
    added_at: i64,
};

/// The roles a vault's key is wrapped for.
pub fn vault_roles(
    connection: *db.Db,
    arena: std.mem.Allocator,
    vault: []const u8,
    instance: []const u8,
) db.Error![]const VaultRole {
    std.debug.assert(vault.len > 0);
    std.debug.assert(instance.len > 0);

    var select = try connection.prepare(
        "SELECT vault, instance, role, wrapped, holder, added_by, added_at FROM vault_roles " ++
            "WHERE vault = ?1 AND instance = ?2 ORDER BY role LIMIT ?3",
    );
    defer select.finalize();

    try select.bind_text(1, vault);
    try select.bind_text(2, instance);
    try select.bind_int(3, roles_max);

    var found: std.ArrayList(VaultRole) = .empty;

    while (try select.step()) {
        found.append(arena, try select.read(VaultRole, arena)) catch return error.OutOfMemory;
    }

    std.debug.assert(found.items.len <= roles_max);

    return found.items;
}

/// The vaults whose key has the fingerprint `holder`, wrapped for a role: what opens a
/// record sealed with that key.
pub fn by_holder(
    connection: *db.Db,
    arena: std.mem.Allocator,
    holder: []const u8,
) db.Error![]const VaultRole {
    std.debug.assert(holder.len > 0);
    std.debug.assert(roles_max > 0);

    var select = try connection.prepare(
        "SELECT vault, instance, role, wrapped, holder, added_by, added_at FROM vault_roles " ++
            "WHERE holder = ?1 ORDER BY role LIMIT ?2",
    );
    defer select.finalize();

    try select.bind_text(1, holder);
    try select.bind_int(2, roles_max);

    var found: std.ArrayList(VaultRole) = .empty;

    while (try select.step()) {
        found.append(arena, try select.read(VaultRole, arena)) catch return error.OutOfMemory;
    }

    return found.items;
}

/// Wraps a vault's key for a role, or wraps it again.
pub fn put_vault_role(connection: *db.Db, given: VaultRole) db.Error!void {
    std.debug.assert(given.vault.len > 0 and given.instance.len > 0);
    std.debug.assert(given.role.len > 0 and given.wrapped.len > 0);

    var statement = try connection.prepare(
        "INSERT INTO vault_roles (vault, instance, role, wrapped, holder, added_by, added_at) " ++
            "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7) ON CONFLICT (vault, instance, role) " ++
            "DO UPDATE SET wrapped = ?4, holder = ?5, added_by = ?6, added_at = ?7",
    );
    defer statement.finalize();

    try statement.bind_text(1, given.vault);
    try statement.bind_text(2, given.instance);
    try statement.bind_text(3, given.role);
    try statement.bind_text(4, given.wrapped);
    try statement.bind_text(5, given.holder);
    try statement.bind_text(6, given.added_by);
    try statement.bind_int(7, given.added_at);
    try statement.exec();
}
