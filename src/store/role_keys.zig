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
    /// While the role's key is being replaced, vault by vault: the new public key.
    next_public_key: []const u8 = "",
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
        "SELECT role, public_key, made_by, made_at, next_public_key FROM role_keys " ++
            "WHERE role = ?1",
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
        "UPDATE role_keys SET public_key = ?2, made_by = ?3, made_at = ?4, " ++
            "next_public_key = '' WHERE role = ?1",
    );
    defer statement.finalize();

    try statement.bind_text(1, key.role);
    try statement.bind_text(2, key.public_key);
    try statement.bind_text(3, key.made_by);
    try statement.bind_int(4, key.made_at);
    try statement.exec();

    // A replacement on its way for the old key is dropped with it.
    const dropped = [_][:0]const u8{
        "UPDATE vault_roles SET next_wrapped = '' WHERE role = ?1",
        "DELETE FROM role_key_next WHERE role = ?1",
    };

    inline for (dropped) |step| {
        var drop = try connection.prepare(step);
        defer drop.finalize();

        try drop.bind_text(1, key.role);
        try drop.exec();
    }
}

/// The role's private key wrapped for one of `user_id`'s keys (`key_id`), or for any of
/// theirs when `key_id` is empty; null when they hold no such copy.
pub fn wrapped_for(
    connection: *db.Db,
    arena: std.mem.Allocator,
    name: []const u8,
    user_id: []const u8,
    key_id: []const u8,
) db.Error!?[]const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(user_id.len > 0);

    var select = try connection.prepare(
        "SELECT wrapped FROM role_key_holders WHERE role = ?1 AND user_id = ?2 " ++
            "AND (?3 = '' OR key_id = ?3) LIMIT 1",
    );
    defer select.finalize();

    try select.bind_text(1, name);
    try select.bind_text(2, user_id);
    try select.bind_text(3, key_id);

    if (!try select.step()) {
        return null;
    }

    const row = try select.read(struct {
        wrapped: []const u8,
    }, arena);

    return row.wrapped;
}

/// A copy of the role's private key for one person's key, wrapped for it.
pub const Copy = struct {
    role: []const u8,
    user_id: []const u8,
    key_id: []const u8,
    wrapped: []const u8,
    by: []const u8,
    at: i64,
};

/// Gives one of a person's keys a copy of the role's private key.
pub fn hold(connection: *db.Db, copy: Copy) db.Error!void {
    std.debug.assert(copy.role.len > 0 and copy.user_id.len > 0);
    std.debug.assert(copy.key_id.len > 0 and copy.wrapped.len > 0 and copy.by.len > 0);

    var statement = try connection.prepare(
        "INSERT INTO role_key_holders (role, user_id, key_id, wrapped, added_by, added_at) " ++
            "VALUES (?1, ?2, ?3, ?4, ?5, ?6) ON CONFLICT (role, user_id, key_id) " ++
            "DO UPDATE SET wrapped = ?4, added_by = ?5, added_at = ?6",
    );
    defer statement.finalize();

    try statement.bind_text(1, copy.role);
    try statement.bind_text(2, copy.user_id);
    try statement.bind_text(3, copy.key_id);
    try statement.bind_text(4, copy.wrapped);
    try statement.bind_text(5, copy.by);
    try statement.bind_int(6, copy.at);
    try statement.exec();
}

/// Drops every role key copy wrapped for one of a person's keys, the next key's too: that
/// browser is forgotten.
pub fn drop_key(connection: *db.Db, user_id: []const u8, key_id: []const u8) db.Error!u32 {
    std.debug.assert(user_id.len > 0);
    std.debug.assert(key_id.len > 0);

    var next = try connection.prepare(
        "DELETE FROM role_key_next WHERE user_id = ?1 AND key_id = ?2",
    );
    defer next.finalize();

    try next.bind_text(1, user_id);
    try next.bind_text(2, key_id);
    try next.exec();

    var statement = try connection.prepare(
        "DELETE FROM role_key_holders WHERE user_id = ?1 AND key_id = ?2",
    );
    defer statement.finalize();

    try statement.bind_text(1, user_id);
    try statement.bind_text(2, key_id);
    try statement.exec();

    return connection.changes();
}

/// One key of someone holding a role that has no copy of the role's key yet.
pub const Waiting = struct {
    user_id: []const u8,
    key_id: []const u8,
    public_key: []const u8,
};

/// The keys of those holding the role `name` (administrators with them) that hold no copy
/// of the role's key: those a holder's browser gives one to next.
pub fn waiting(
    connection: *db.Db,
    arena: std.mem.Allocator,
    name: []const u8,
) db.Error![]const Waiting {
    std.debug.assert(name.len > 0);
    std.debug.assert(waiting_max > 0);

    var select = try connection.prepare(
        "SELECT DISTINCT r.user_id, k.key_id, k.public_key FROM user_roles r " ++
            "JOIN person_keys k ON k.user_id = r.user_id " ++
            "WHERE r.role IN (?1, ?2) AND NOT EXISTS (SELECT 1 FROM role_key_holders h " ++
            "WHERE h.role = ?1 AND h.user_id = r.user_id AND h.key_id = k.key_id) " ++
            "ORDER BY r.user_id, k.key_id LIMIT ?3",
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

/// How many copies of the role's key are held by people who no longer hold the role (nor
/// administer the site): while any are, the role needs a new key.
pub fn stale(connection: *db.Db, name: []const u8) db.Error!u32 {
    std.debug.assert(name.len > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare(
        "SELECT count(*) FROM role_key_holders h WHERE h.role = ?1 AND NOT EXISTS " ++
            "(SELECT 1 FROM user_roles r WHERE r.user_id = h.user_id AND r.role IN (?1, ?2))",
    );
    defer select.finalize();

    try select.bind_text(1, name);
    try select.bind_text(2, role.admin);

    std.debug.assert(try select.step());

    return @intCast(select.read_int());
}

/// Every key of those holding the role `name` (administrators with them): who a new key
/// of the role is wrapped for.
pub fn holder_keys(
    connection: *db.Db,
    arena: std.mem.Allocator,
    name: []const u8,
) db.Error![]const Waiting {
    std.debug.assert(name.len > 0);
    std.debug.assert(waiting_max > 0);

    var select = try connection.prepare(
        "SELECT DISTINCT r.user_id, k.key_id, k.public_key FROM user_roles r " ++
            "JOIN person_keys k ON k.user_id = r.user_id WHERE r.role IN (?1, ?2) " ++
            "ORDER BY r.user_id, k.key_id LIMIT ?3",
    );
    defer select.finalize();

    try select.bind_text(1, name);
    try select.bind_text(2, role.admin);
    try select.bind_int(3, waiting_max);

    var found: std.ArrayList(Waiting) = .empty;

    while (try select.step()) {
        found.append(arena, try select.read(Waiting, arena)) catch return error.OutOfMemory;
    }

    return found.items;
}

/// Most vaults one write seals again for a role's next key; more take more writes.
pub const rotated_max: u32 = 500;

/// The vaults whose key is wrapped for the role and not yet for its next key, by vault and
/// instance, the first `limit`: every one while no new key is on its way.
pub fn role_vaults(
    connection: *db.Db,
    arena: std.mem.Allocator,
    name: []const u8,
    limit: u32,
) db.Error![]const VaultRole {
    std.debug.assert(name.len > 0);
    std.debug.assert(limit > 0 and limit <= rotated_max);

    var select = try connection.prepare(
        "SELECT vault, instance, role, wrapped, holder, added_by, added_at FROM vault_roles " ++
            "WHERE role = ?1 AND next_wrapped = '' ORDER BY vault, instance LIMIT ?2",
    );
    defer select.finalize();

    try select.bind_text(1, name);
    try select.bind_int(2, limit);

    var found: std.ArrayList(VaultRole) = .empty;

    while (try select.step()) {
        found.append(arena, try select.read(VaultRole, arena)) catch return error.OutOfMemory;
    }

    return found.items;
}

/// How many vaults' keys are wrapped for the role and not yet for its next key.
pub fn role_vault_count(connection: *db.Db, name: []const u8) db.Error!u32 {
    std.debug.assert(name.len > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare(
        "SELECT count(*) FROM vault_roles WHERE role = ?1 AND next_wrapped = ''",
    );
    defer select.finalize();

    try select.bind_text(1, name);

    std.debug.assert(try select.step());

    return @intCast(select.read_int());
}

/// Starts replacing the role's key: the new public key, which vaults are sealed for next.
pub fn start_next(connection: *db.Db, name: []const u8, public_key: []const u8) db.Error!void {
    std.debug.assert(name.len > 0);
    std.debug.assert(public_key.len > 0);

    var statement = try connection.prepare(
        "UPDATE role_keys SET next_public_key = ?2 WHERE role = ?1",
    );
    defer statement.finalize();

    try statement.bind_text(1, name);
    try statement.bind_text(2, public_key);
    try statement.exec();
}

/// A copy of the role's next key for one person's key, kept aside until the key changes.
pub fn hold_next(connection: *db.Db, copy: Copy) db.Error!void {
    std.debug.assert(copy.role.len > 0 and copy.user_id.len > 0);
    std.debug.assert(copy.key_id.len > 0 and copy.wrapped.len > 0);

    var statement = try connection.prepare(
        "INSERT INTO role_key_next (role, user_id, key_id, wrapped, added_by, added_at) " ++
            "VALUES (?1, ?2, ?3, ?4, ?5, ?6) ON CONFLICT (role, user_id, key_id) " ++
            "DO UPDATE SET wrapped = ?4",
    );
    defer statement.finalize();

    try statement.bind_text(1, copy.role);
    try statement.bind_text(2, copy.user_id);
    try statement.bind_text(3, copy.key_id);
    try statement.bind_text(4, copy.wrapped);
    try statement.bind_text(5, copy.by);
    try statement.bind_int(6, copy.at);
    try statement.exec();
}

/// One vault's key wrapped for the role's next key; false when the vault holds no wrap for
/// the role.
pub fn seal_next(
    connection: *db.Db,
    vault: []const u8,
    instance: []const u8,
    name: []const u8,
    wrapped: []const u8,
) db.Error!bool {
    std.debug.assert(vault.len > 0 and instance.len > 0);
    std.debug.assert(name.len > 0 and wrapped.len > 0);

    var statement = try connection.prepare(
        "UPDATE vault_roles SET next_wrapped = ?4 WHERE vault = ?1 AND instance = ?2 " ++
            "AND role = ?3",
    );
    defer statement.finalize();

    try statement.bind_text(1, vault);
    try statement.bind_text(2, instance);
    try statement.bind_text(3, name);
    try statement.bind_text(4, wrapped);
    try statement.exec();

    return connection.changes() > 0;
}

/// Every vault is sealed for the role's next key: it becomes the role's key, its copies the
/// copies, and the old key and every copy of it are gone.
pub fn finish_next(connection: *db.Db, name: []const u8) db.Error!void {
    std.debug.assert(name.len > 0);
    std.debug.assert(connection.transaction_depth >= 1);

    const steps = [_][:0]const u8{
        "UPDATE vault_roles SET wrapped = next_wrapped, next_wrapped = '' WHERE role = ?1",
        "UPDATE role_keys SET public_key = next_public_key, next_public_key = '' " ++
            "WHERE role = ?1 AND next_public_key <> ''",
        "DELETE FROM role_key_holders WHERE role = ?1",
        "INSERT INTO role_key_holders (role, user_id, key_id, wrapped, added_by, added_at) " ++
            "SELECT role, user_id, key_id, wrapped, added_by, added_at FROM role_key_next " ++
            "WHERE role = ?1",
        "DELETE FROM role_key_next WHERE role = ?1",
    };

    inline for (steps) |step| {
        var statement = try connection.prepare(step);
        defer statement.finalize();

        try statement.bind_text(1, name);
        try statement.exec();
    }
}
