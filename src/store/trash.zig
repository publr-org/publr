const std = @import("std");
const ids = @import("../lib/id.zig");
const next_id = @import("next_id.zig");
const db = @import("../lib/db.zig");

pub const id_len = ids.len;
/// Entries answered at once, at most.
pub const entries_max: u32 = 200;

/// One row of `trash`, without its copy. Field order is the column order of `select_entry`.
pub const Entry = struct {
    id: []const u8,
    kind: []const u8,
    key: []const u8,
    label: []const u8,
    removed_by: []const u8,
    device_id: []const u8,
    conversation_id: []const u8,
    removed_at: i64,
    keep_until: i64,
};

const select_entry = "SELECT id, kind, key, label, removed_by, device_id, conversation_id, " ++
    "removed_at, keep_until FROM trash";

pub const New = struct {
    kind: []const u8,
    key: []const u8,
    label: []const u8,
    removed_by: []const u8 = "",
    device_id: []const u8 = "",
    conversation_id: []const u8 = "",
    keep_until: i64,
    copy: []const u8,
    /// The keys of the media files set aside, one per line.
    files: []const u8 = "",
};

pub fn insert(
    connection: *db.Db,
    io: std.Io,
    arena: std.mem.Allocator,
    new: New,
    now_ms: i64,
) db.Error![]const u8 {
    std.debug.assert(new.kind.len > 0 and new.key.len > 0);
    std.debug.assert(new.keep_until >= now_ms);

    var id_buffer: [id_len]u8 = undefined;
    const made = try next_id.next("trash", connection, io, now_ms, &id_buffer);
    const id = arena.dupe(u8, made) catch return error.OutOfMemory;
    var statement = try connection.prepare(
        "INSERT INTO trash (id, kind, key, label, removed_by, device_id, conversation_id, " ++
            "removed_at, keep_until, copy, files) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, " ++
            "?10, ?11)",
    );
    defer statement.finalize();

    try statement.bind_text(1, id);
    try statement.bind_text(2, new.kind);
    try statement.bind_text(3, new.key);
    try statement.bind_text(4, new.label);
    try statement.bind_text(5, new.removed_by);
    try statement.bind_text(6, new.device_id);
    try statement.bind_text(7, new.conversation_id);
    try statement.bind_int(8, now_ms);
    try statement.bind_int(9, new.keep_until);
    try statement.bind_text(10, new.copy);
    try statement.bind_text(11, new.files);
    try statement.exec();

    return id;
}

/// The type of a deleted file, in the copy its entry keeps: its record's row comes first.
const file_type = "json_extract(copy, '$[0].rows[0].type_id')";

/// Leaves out the files of the types the JSON array `?4` names.
const not_closed = " AND (?4 = '[]' OR kind <> 'media' OR " ++ file_type ++
    " NOT IN (SELECT value FROM json_each(?4)))";

/// Which entries a page reads: a conversation's only when named, newest first, `limit` of
/// them from `offset`.
pub const Window = struct {
    conversation_id: []const u8 = "",
    offset: u32 = 0,
    limit: u32,
    /// The types whose files are left out, by id: a JSON array.
    closed_types: []const u8 = "[]",
};

pub fn page(connection: *db.Db, arena: std.mem.Allocator, window: Window) db.Error![]Entry {
    std.debug.assert(window.limit > 0 and window.limit <= entries_max);
    std.debug.assert(window.conversation_id.len <= 64);

    var select = try connection.prepare(select_entry ++
        " WHERE (?1 = '' OR conversation_id = ?1)" ++ not_closed ++
        " ORDER BY removed_at DESC, id DESC LIMIT ?2 OFFSET ?3");
    defer select.finalize();

    try select.bind_text(1, window.conversation_id);
    try select.bind_int(2, window.limit);
    try select.bind_int(3, window.offset);
    try select.bind_text(4, window.closed_types);

    var rows: std.ArrayList(Entry) = .empty;

    while (try select.step()) {
        std.debug.assert(rows.items.len < window.limit);
        rows.append(arena, try select.read(Entry, arena)) catch return error.OutOfMemory;
    }

    return rows.items;
}

/// How many entries the trash holds, the files of `closed_types` left out; a conversation's
/// only, when named.
pub fn count(
    connection: *db.Db,
    conversation_id: []const u8,
    closed_types: []const u8,
) db.Error!u32 {
    std.debug.assert(conversation_id.len <= 64);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare(
        "SELECT count(*) FROM trash WHERE (?1 = '' OR conversation_id = ?1)" ++ not_closed,
    );
    defer select.finalize();

    try select.bind_text(1, conversation_id);
    try select.bind_text(4, closed_types);

    std.debug.assert(try select.step());

    return @intCast(select.read_int());
}

/// The types of the deleted files the trash holds, by id, each once.
pub fn file_types(connection: *db.Db, arena: std.mem.Allocator) db.Error![]const []const u8 {
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare("SELECT DISTINCT " ++ file_type ++
        " AS type_id FROM trash WHERE kind = 'media' AND " ++ file_type ++ " IS NOT NULL");
    defer select.finalize();

    const Row = struct {
        type_id: []const u8,
    };
    var types: std.ArrayList([]const u8) = .empty;

    while (try select.step()) {
        const row = try select.read(Row, arena);

        std.debug.assert(row.type_id.len > 0);
        types.append(arena, row.type_id) catch return error.OutOfMemory;
    }

    return types.items;
}

/// The type of the deleted file this entry keeps, by id; null for an entry of anything else.
pub fn file_type_of(
    connection: *db.Db,
    arena: std.mem.Allocator,
    id: []const u8,
) db.Error!?[]const u8 {
    std.debug.assert(id.len > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare("SELECT " ++ file_type ++
        " AS type_id FROM trash WHERE id = ?1 AND kind = 'media'");
    defer select.finalize();

    try select.bind_text(1, id);

    if (!try select.step()) {
        return null;
    }

    const Row = struct {
        type_id: ?[]const u8,
    };

    return (try select.read(Row, arena)).type_id;
}

pub fn get(connection: *db.Db, arena: std.mem.Allocator, id: []const u8) db.Error!?Entry {
    // A caller's text: no row is kept under an empty key.
    if (id.len == 0) {
        return null;
    }

    std.debug.assert(id.len > 0);

    var select = try connection.prepare(select_entry ++ " WHERE id = ?1");
    defer select.finalize();

    try select.bind_text(1, id);

    if (!try select.step()) {
        return null;
    }

    return try select.read(Entry, arena);
}

pub fn copy_of(connection: *db.Db, arena: std.mem.Allocator, id: []const u8) db.Error!?[]const u8 {
    // A caller's text: no row is kept under an empty key.
    if (id.len == 0) {
        return null;
    }

    std.debug.assert(id.len > 0);

    var select = try connection.prepare("SELECT copy FROM trash WHERE id = ?1");
    defer select.finalize();

    try select.bind_text(1, id);

    if (!try select.step()) {
        return null;
    }

    const Row = struct {
        copy: []const u8,
    };

    return (try select.read(Row, arena)).copy;
}

pub fn delete(connection: *db.Db, id: []const u8) db.Error!bool {
    std.debug.assert(id.len > 0);

    var statement = try connection.prepare("DELETE FROM trash WHERE id = ?1");
    defer statement.finalize();

    try statement.bind_text(1, id);
    try statement.exec();

    return connection.changes() == 1;
}

/// The entries kept past their time, the oldest `limit` of them.
pub fn expired(
    connection: *db.Db,
    arena: std.mem.Allocator,
    now_ms: i64,
    limit: u32,
) db.Error![]Entry {
    std.debug.assert(now_ms >= 0);
    std.debug.assert(limit > 0 and limit <= entries_max);

    var select = try connection.prepare(select_entry ++
        " WHERE keep_until <= ?1 ORDER BY removed_at LIMIT ?2");
    defer select.finalize();

    try select.bind_int(1, now_ms);
    try select.bind_int(2, limit);

    var rows: std.ArrayList(Entry) = .empty;

    while (try select.step()) {
        rows.append(arena, try select.read(Entry, arena)) catch return error.OutOfMemory;
    }

    return rows.items;
}

/// The entries of `kind` whose key starts `<prefix>/`, oldest first, at most `limit`: a
/// plugin's data in the trash, each piece its own entry keyed `<plugin>/<piece>`.
pub fn under(
    connection: *db.Db,
    arena: std.mem.Allocator,
    kind: []const u8,
    prefix: []const u8,
    limit: u32,
) db.Error![]Entry {
    std.debug.assert(kind.len > 0);
    std.debug.assert(prefix.len > 0);
    std.debug.assert(limit > 0 and limit <= entries_max);

    var select = try connection.prepare(select_entry ++
        " WHERE kind = ?1 AND substr(key, 1, length(?2) + 1) = ?2 || '/' " ++
        "ORDER BY removed_at LIMIT ?3");
    defer select.finalize();

    try select.bind_text(1, kind);
    try select.bind_text(2, prefix);
    try select.bind_int(3, limit);

    var rows: std.ArrayList(Entry) = .empty;

    while (try select.step()) {
        rows.append(arena, try select.read(Entry, arena)) catch return error.OutOfMemory;
    }

    return rows.items;
}

/// The newest entry of `kind` keyed `key`, by its id.
pub fn id_of(
    connection: *db.Db,
    arena: std.mem.Allocator,
    kind: []const u8,
    key: []const u8,
) db.Error!?[]const u8 {
    std.debug.assert(kind.len > 0);
    std.debug.assert(key.len > 0);

    var select = try connection.prepare(
        "SELECT id FROM trash WHERE kind = ?1 AND key = ?2 ORDER BY removed_at DESC LIMIT 1",
    );
    defer select.finalize();

    try select.bind_text(1, kind);
    try select.bind_text(2, key);

    if (!try select.step()) {
        return null;
    }

    const Id = struct {
        id: []const u8,
    };

    return (try select.read(Id, arena)).id;
}

/// The keys of every entry of `kind`, at most `limit`.
pub fn keys_of(
    connection: *db.Db,
    arena: std.mem.Allocator,
    kind: []const u8,
    limit: u32,
) db.Error![]const []const u8 {
    std.debug.assert(kind.len > 0);
    std.debug.assert(limit > 0 and limit <= entries_max);

    var select = try connection.prepare("SELECT key FROM trash WHERE kind = ?1 LIMIT ?2");
    defer select.finalize();

    try select.bind_text(1, kind);
    try select.bind_int(2, limit);

    const Key = struct {
        key: []const u8,
    };
    var keys: std.ArrayList([]const u8) = .empty;

    while (try select.step()) {
        const row = try select.read(Key, arena);

        keys.append(arena, row.key) catch return error.OutOfMemory;
    }

    return keys.items;
}

/// The keys of the files an entry set aside, one per line.
pub fn files_of(connection: *db.Db, arena: std.mem.Allocator, id: []const u8) db.Error![]const u8 {
    std.debug.assert(id.len > 0);

    var select = try connection.prepare("SELECT files FROM trash WHERE id = ?1");
    defer select.finalize();

    try select.bind_text(1, id);

    if (!try select.step()) {
        return "";
    }

    const Row = struct {
        files: []const u8,
    };

    return (try select.read(Row, arena)).files;
}

/// Every entry kept `keep_ms` from when it was removed.
pub fn keep_all(connection: *db.Db, keep_ms: i64) db.Error!void {
    std.debug.assert(keep_ms > 0);

    var statement = try connection.prepare("UPDATE trash SET keep_until = removed_at + ?1");
    defer statement.finalize();

    try statement.bind_int(1, keep_ms);
    try statement.exec();
}

/// The modules plugins in the trash name (current, next, previous): kept on disk, so
/// restoring a plugin finds its module.
pub fn plugin_modules(
    connection: *db.Db,
    arena: std.mem.Allocator,
    limit: u32,
) db.Error![]const []const u8 {
    std.debug.assert(limit > 0);
    std.debug.assert(entries_max > 0);

    var select = try connection.prepare(
        "SELECT DISTINCT field.value AS hash FROM trash, json_tree(trash.copy) AS field " ++
            "WHERE trash.kind = 'plugin' AND field.type = 'text' " ++
            "AND field.key IN ('hash', 'next_hash', 'previous_hash') LIMIT ?1",
    );
    defer select.finalize();

    try select.bind_int(1, limit);

    const Hash = struct {
        hash: []const u8,
    };
    var hashes: std.ArrayList([]const u8) = .empty;

    while (try select.step()) {
        std.debug.assert(hashes.items.len < limit);
        const row = try select.read(Hash, arena);

        hashes.append(arena, row.hash) catch return error.OutOfMemory;
    }

    return hashes.items;
}
