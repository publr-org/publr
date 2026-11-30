//! What the site kept under a plugin's old name moved to its new one (`.renamed`), and the
//! `renamed` rows that remember each move: an old name moves once, so a plugin that takes
//! the old name later never has its data moved away.
const std = @import("std");
const db = @import("../lib/db.zig");

pub const text_len_max: u32 = 128;

/// Whether `old` of `kind` (in `scope`: a provider's contract) moved already.
pub fn done(
    connection: *db.Db,
    kind: []const u8,
    scope: []const u8,
    old: []const u8,
) db.Error!bool {
    std.debug.assert(kind.len > 0 and kind.len <= text_len_max);
    std.debug.assert(old.len > 0 and old.len <= text_len_max);

    var select = try connection.prepare(
        "SELECT 1 FROM renamed WHERE kind = ?1 AND scope = ?2 AND old_name = ?3",
    );
    defer select.finalize();

    try select.bind_text(1, kind);
    try select.bind_text(2, scope);
    try select.bind_text(3, old);

    return try select.step();
}

pub const Move = struct {
    kind: []const u8,
    scope: []const u8 = "",
    old: []const u8,
    new: []const u8,
    plugin: []const u8,
};

/// Remembers that `move` was made.
pub fn record(connection: *db.Db, move: Move, now_ms: i64) db.Error!void {
    std.debug.assert(move.kind.len > 0 and move.old.len > 0);
    std.debug.assert(move.new.len > 0 and move.plugin.len > 0);

    var insert = try connection.prepare(
        "INSERT OR IGNORE INTO renamed (kind, scope, old_name, new_name, plugin, moved_at) " ++
            "VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
    );
    defer insert.finalize();

    try insert.bind_text(1, move.kind);
    try insert.bind_text(2, move.scope);
    try insert.bind_text(3, move.old);
    try insert.bind_text(4, move.new);
    try insert.bind_text(5, move.plugin);
    try insert.bind_int(6, now_ms);
    try insert.exec();
}

/// Each statement run with `?1` the old name and `?2` the new one.
fn each(
    connection: *db.Db,
    comptime statements: []const []const u8,
    old: []const u8,
    new: []const u8,
) db.Error!void {
    std.debug.assert(old.len > 0 and new.len > 0);
    comptime std.debug.assert(statements.len > 0);

    inline for (statements) |sql| {
        var statement = try connection.prepare(sql);
        defer statement.finalize();

        try statement.bind_text(1, old);
        try statement.bind_text(2, new);
        try statement.exec();
    }
}

/// Role `old`'s row, grants, holders and declarations under `new`, and Private types that
/// reach `old` reaching `new`. A row `new` has already keeps its words; the grants and
/// holders of both are kept.
pub fn move_role(
    connection: *db.Db,
    old: []const u8,
    new: []const u8,
    now_ms: i64,
) db.Error!void {
    std.debug.assert(old.len > 0 and new.len > 0);
    std.debug.assert(now_ms >= 0);

    var insert = try connection.prepare(
        "INSERT OR IGNORE INTO roles (name, label, description, owner, created_at, updated_at) " ++
            "SELECT ?2, label, description, owner, created_at, ?3 FROM roles WHERE name = ?1",
    );
    defer insert.finalize();

    try insert.bind_text(1, old);
    try insert.bind_text(2, new);
    try insert.bind_int(3, now_ms);
    try insert.exec();

    try each(connection, &.{
        "INSERT OR IGNORE INTO role_grants (role, pattern) " ++
            "SELECT ?2, pattern FROM role_grants WHERE role = ?1",
        "INSERT OR IGNORE INTO user_roles (user_id, role) " ++
            "SELECT user_id, ?2 FROM user_roles WHERE role = ?1",
        "DELETE FROM user_roles WHERE role = ?1 AND ?2 IS NOT NULL",
        "INSERT OR IGNORE INTO role_declarations (owner, role, pattern) " ++
            "SELECT owner, ?2, pattern FROM role_declarations WHERE role = ?1",
        "DELETE FROM role_declarations WHERE role = ?1 AND ?2 IS NOT NULL",
        "DELETE FROM roles WHERE name = ?1 AND ?2 IS NOT NULL",
        roles_in("content_types"),
        roles_in("taxonomies"),
    }, old, new);
}

/// A type's `roles` (the Private type's readers) naming `?1` name `?2` in its place.
fn roles_in(comptime table: []const u8) []const u8 {
    comptime std.debug.assert(table.len > 0);

    return "UPDATE " ++ table ++ " SET definition = json_set(definition, '$.roles', " ++
        "(SELECT json_group_array(CASE WHEN value = ?1 THEN ?2 ELSE value END) " ++
        "FROM json_each(definition, '$.roles'))) " ++
        "WHERE EXISTS (SELECT 1 FROM json_each(definition, '$.roles') WHERE value = ?1)";
}

/// The plugin that declared role `name`, or null when there is no such role.
pub fn role_owner(
    connection: *db.Db,
    arena: std.mem.Allocator,
    name: []const u8,
) db.Error!?[]const u8 {
    std.debug.assert(name.len > 0);

    var select = try connection.prepare("SELECT owner FROM roles WHERE name = ?1");
    defer select.finalize();

    try select.bind_text(1, name);

    if (!try select.step()) {
        return null;
    }

    return (try select.read(struct {
        owner: []const u8,
    }, arena)).owner;
}

/// The accounts of user type `old` of type `new`, and what an administrator chose for it.
pub fn move_user_type(connection: *db.Db, old: []const u8, new: []const u8) db.Error!void {
    std.debug.assert(old.len > 0 and new.len > 0);
    std.debug.assert(!std.mem.eql(u8, old, new));

    try each(connection, &.{
        "INSERT OR IGNORE INTO user_types (user_id, user_type) " ++
            "SELECT user_id, ?2 FROM user_types WHERE user_type = ?1",
        "DELETE FROM user_types WHERE user_type = ?1 AND ?2 IS NOT NULL",
        "INSERT OR IGNORE INTO settings (key, value, updated_at) " ++
            "SELECT 'user_type.' || ?2, value, updated_at FROM settings " ++
            "WHERE key = 'user_type.' || ?1",
        "DELETE FROM settings WHERE key = 'user_type.' || ?1 AND ?2 IS NOT NULL",
    }, old, new);
}

/// The accounts linked through sign-in provider `old` linked through `new`.
pub fn move_identities(connection: *db.Db, old: []const u8, new: []const u8) db.Error!void {
    std.debug.assert(old.len > 0 and new.len > 0);
    std.debug.assert(!std.mem.eql(u8, old, new));

    try each(connection, &.{
        "UPDATE OR IGNORE identities SET provider = ?2 WHERE provider = ?1",
    }, old, new);
}

/// Every content type's top-level provider field picking from `contract`, as
/// `(type id, field)`.
pub const ProviderField = struct {
    type_id: []const u8,
    field: []const u8,
};

pub fn provider_fields(
    connection: *db.Db,
    arena: std.mem.Allocator,
    contract: []const u8,
) db.Error![]const ProviderField {
    std.debug.assert(contract.len > 0);

    var select = try connection.prepare(
        "SELECT t.id AS type_id, json_extract(f.value, '$.name') AS field " ++
            "FROM content_types t, json_each(t.definition, '$.fields') f " ++
            "WHERE json_extract(f.value, '$.kind') = 'provider' " ++
            "AND json_extract(f.value, '$.options.provider.contract') = ?1",
    );
    defer select.finalize();

    try select.bind_text(1, contract);

    var found: std.ArrayList(ProviderField) = .empty;

    while (try select.step()) {
        try found.append(arena, try select.read(ProviderField, arena));
    }

    return found.items;
}

/// Content of type `type_id` naming provider `old` in `field` (in each combination, and in
/// its history) names `new`.
pub fn move_provider_values(
    connection: *db.Db,
    found: ProviderField,
    old: []const u8,
    new: []const u8,
) db.Error!void {
    std.debug.assert(old.len > 0 and new.len > 0);
    std.debug.assert(found.field.len > 0);

    const statements = [_][]const u8{
        "UPDATE record_values SET value = ?2 WHERE type_id = ?3 AND value = ?1 AND " ++
            "(field = ?4 OR substr(field, 1, length(?4) + 1) = ?4 || '@')",
        "UPDATE snapshots SET document = json_set(document, '$.' || ?4, ?2) " ++
            "WHERE record IN (SELECT id FROM records WHERE type_id = ?3) " ++
            "AND json_extract(document, '$.' || ?4) = ?1",
    };

    inline for (statements) |sql| {
        var statement = try connection.prepare(sql);
        defer statement.finalize();

        try statement.bind_text(1, old);
        try statement.bind_text(2, new);
        try statement.bind_text(3, found.type_id);
        try statement.bind_text(4, found.field);
        try statement.exec();
    }
}

/// Plugin `plugin`'s internal records of collection `kind` naming provider `old` in `field`
/// name `new`.
pub fn move_internal_provider(
    connection: *db.Db,
    plugin: []const u8,
    kind: []const u8,
    field: []const u8,
    old: []const u8,
    new: []const u8,
) db.Error!void {
    std.debug.assert(plugin.len > 0 and kind.len > 0 and field.len > 0);
    std.debug.assert(old.len > 0 and new.len > 0);

    const statements = [_][]const u8{
        "UPDATE internal_record_values SET value = ?2 WHERE field = ?5 AND value = ?1 AND " ++
            "record IN (SELECT id FROM internal_records WHERE plugin = ?3 AND kind = ?4)",
        "UPDATE internal_records SET document = json_set(document, '$.' || ?5, ?2) " ++
            "WHERE plugin = ?3 AND kind = ?4 AND json_extract(document, '$.' || ?5) = ?1",
    };

    inline for (statements) |sql| {
        var statement = try connection.prepare(sql);
        defer statement.finalize();

        try statement.bind_text(1, old);
        try statement.bind_text(2, new);
        try statement.bind_text(3, plugin);
        try statement.bind_text(4, kind);
        try statement.bind_text(5, field);
        try statement.exec();
    }
}

/// The tables whose `field` keys a value under its combination (`title@language=pl`).
pub const keyed_tables = [_][]const u8{ "record_values", "term_values", "user_values" };
/// Their search indexes, each beside its values' table.
pub const search_tables = [_][]const u8{ "record_search", "term_search", "user_search" };

/// The distinct keys in `table` holding a combination that mentions `needle`.
pub fn keys_naming(
    connection: *db.Db,
    arena: std.mem.Allocator,
    comptime table: []const u8,
    needle: []const u8,
) db.Error![]const []const u8 {
    std.debug.assert(needle.len > 0);

    var select = try connection.prepare(
        "SELECT DISTINCT field FROM " ++ table ++ " WHERE instr(field, '@') > 0 " ++
            "AND instr(substr(field, instr(field, '@')), ?1) > 0",
    );
    defer select.finalize();

    try select.bind_text(1, needle);

    var found: std.ArrayList([]const u8) = .empty;

    while (try select.step()) {
        const row = try select.read(struct {
            field: []const u8,
        }, arena);

        try found.append(arena, row.field);
    }

    return found.items;
}

/// Every value kept under key `old` in `table` kept under `new`; one `new` holds already
/// is left as it was.
pub fn rekey(
    connection: *db.Db,
    comptime table: []const u8,
    comptime search: []const u8,
    old: []const u8,
    new: []const u8,
) db.Error!void {
    std.debug.assert(old.len > 0 and new.len > 0);

    try each(connection, &.{
        "UPDATE OR IGNORE " ++ table ++ " SET field = ?2 WHERE field = ?1",
        "UPDATE " ++ search ++ " SET field = ?2 WHERE field = ?1",
    }, old, new);
}

/// A text kept in a row, by its rowid.
pub const Text = struct {
    id: i64,
    text: []const u8,
};

/// The rows of `table` whose `column` holds `needle`, with that text: the documents and
/// definitions a rename rewrites.
pub fn texts_naming(
    connection: *db.Db,
    arena: std.mem.Allocator,
    comptime table: []const u8,
    comptime column: []const u8,
    needle: []const u8,
) db.Error![]const Text {
    std.debug.assert(needle.len > 0);

    var select = try connection.prepare(
        "SELECT rowid AS id, " ++ column ++ " AS text FROM " ++ table ++
            " WHERE instr(" ++ column ++ ", ?1) > 0",
    );
    defer select.finalize();

    try select.bind_text(1, needle);

    var found: std.ArrayList(Text) = .empty;

    while (try select.step()) {
        try found.append(arena, try select.read(Text, arena));
    }

    return found.items;
}

pub fn set_text(
    connection: *db.Db,
    comptime table: []const u8,
    comptime column: []const u8,
    id: i64,
    text: []const u8,
) db.Error!void {
    std.debug.assert(text.len > 0);

    var update = try connection.prepare(
        "UPDATE " ++ table ++ " SET " ++ column ++ " = ?2 WHERE rowid = ?1",
    );
    defer update.finalize();

    try update.bind_int(1, id);
    try update.bind_text(2, text);
    try update.exec();
}

test "an old name moves once" {
    var fixture: db.testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const connection = &fixture.connection;

    try std.testing.expect(!try done(connection, "role", "", "customer"));
    try record(connection, .{
        .kind = "role",
        .old = "customer",
        .new = "shop_customer",
        .plugin = "shop",
    }, 1);
    try std.testing.expect(try done(connection, "role", "", "customer"));
    try std.testing.expect(!try done(connection, "role", "payments", "customer"));
}
