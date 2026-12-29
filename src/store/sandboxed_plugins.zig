const std = @import("std");
const db = @import("../lib/db.zig");
const sandboxed_plugin = @import("../model/sandboxed_plugin.zig");

pub const Error = db.Error || error{NotFound};
pub const list_max: u32 = sandboxed_plugin.sandboxed_plugins_max;

/// One row of `plugins`. Field order is the column order of `select_row`.
pub const Row = struct {
    name: []const u8,
    version: []const u8,
    hash: []const u8,
    manifest: []const u8,
    /// Running: its operations and hooks are loaded. A plugin added and not yet enabled,
    /// or disabled, keeps its row and its grants and runs nothing.
    enabled: bool,
    granted: []const u8,
    denied: []const u8,
    /// Each permission's flags and the types it names, as an administrator left them.
    grants: []const u8,
    /// A newer module uploaded for it, waiting to be applied.
    next_version: ?[]const u8,
    next_hash: ?[]const u8,
    next_manifest: ?[]const u8,
    /// The version the last update replaced, kept to roll back to.
    previous_version: ?[]const u8,
    previous_hash: ?[]const u8,
    previous_manifest: ?[]const u8,
    installed_at: i64,
    updated_at: i64,
};

const select_row = "SELECT name, version, hash, manifest, enabled, granted, denied, " ++
    "grants, next_version, next_hash, next_manifest, previous_version, " ++
    "previous_hash, previous_manifest, installed_at, updated_at FROM sandboxed_plugins";

pub fn get(connection: *db.Db, arena: std.mem.Allocator, name: []const u8) Error!?Row {
    // A caller's text: no row is kept under an empty key or one longer than any.
    if (name.len == 0 or name.len > sandboxed_plugin.name_len_max) {
        return null;
    }

    std.debug.assert(name.len > 0);
    std.debug.assert(name.len <= sandboxed_plugin.name_len_max);

    var select = try connection.prepare(select_row ++ " WHERE name = ?1");
    defer select.finalize();

    try select.bind_text(1, name);

    if (!try select.step()) {
        return null;
    }

    return try select.read(Row, arena);
}

/// A plugin's row for moving it to another version: everything but the manifest of the
/// version before, which the move writes over. A large plugin's row holds three manifests of
/// up to a few hundred kilobytes each.
pub fn get_moving(connection: *db.Db, arena: std.mem.Allocator, name: []const u8) Error!?Row {
    // A caller's text: no row is kept under an empty key or one longer than any.
    if (name.len == 0 or name.len > sandboxed_plugin.name_len_max) {
        return null;
    }

    std.debug.assert(name.len > 0);
    std.debug.assert(name.len <= sandboxed_plugin.name_len_max);

    var select = try connection.prepare("SELECT name, version, hash, manifest, enabled, " ++
        "granted, denied, grants, next_version, next_hash, next_manifest, previous_version, " ++
        "previous_hash, NULL, installed_at, updated_at FROM sandboxed_plugins WHERE name = ?1");
    defer select.finalize();

    try select.bind_text(1, name);

    if (!try select.step()) {
        return null;
    }

    const row = try select.read(Row, arena);

    std.debug.assert(row.previous_manifest == null);

    return row;
}

/// Of an installed plugin's manifest, only what it provides other plugins, as
/// `state.parse_provided` reads it (`provided_keys`): its operations' names, kinds and shapes,
/// its shapes, records, events, contracts, dimensions and field groups, and what it uses of
/// others (what it depends on, works with, calls, provides and registers). Its words, help,
/// examples and pages stay in the database: an orders plugin's manifest is 630 KB, what it
/// provides 200 KB.
pub fn provided_of(
    connection: *db.Db,
    arena: std.mem.Allocator,
    name: []const u8,
) Error!?[]const u8 {
    // A caller's text: no row is kept under an empty key or one longer than any.
    if (name.len == 0 or name.len > sandboxed_plugin.name_len_max) {
        return null;
    }

    std.debug.assert(name.len > 0);
    std.debug.assert(name.len <= sandboxed_plugin.name_len_max);

    var select = try connection.prepare(provided_select);
    defer select.finalize();

    try select.bind_text(1, name);

    if (!try select.step()) {
        return null;
    }

    const row = try select.read(struct {
        provided: []const u8,
    }, arena);

    return row.provided;
}

/// The keys `provided_of` reads: of the manifest, and of each of its operations. A value is
/// copied as it is, or null when missing; a list is copied, or empty when missing.
pub const provided_keys = struct {
    pub const values = [_][]const u8{ "format", "name", "version" };
    pub const lists = [_][]const u8{
        "shapes",
        "content_types",
        "internal_records",
        "events",
        "contracts",
        "dimensions",
        "custom_fields",
        "depends_on",
        "compatible_with",
        "remotes",
        "providers",
        "taxonomies",
    };
    pub const operation_values = [_][]const u8{ "name", "kind", "input_shape", "output_shape" };
    pub const operation_lists = [_][]const u8{ "input", "output" };

    /// Whether `key` is read, of the manifest or (`operation`) of an operation.
    pub fn has(comptime key: []const u8, comptime operation: bool) bool {
        std.debug.assert(key.len > 0);

        const all = if (operation)
            operation_values ++ operation_lists
        else
            values ++ lists ++ [_][]const u8{"operations"};

        for (all) |known| {
            if (std.mem.eql(u8, known, key)) {
                return true;
            }
        }

        return false;
    }
};

const provided_select = blk: {
    var operation: []const u8 = "";

    for (provided_keys.operation_values) |key| {
        operation = operation ++ "'" ++ key ++ "', operation.value -> '$." ++ key ++ "', ";
    }

    for (provided_keys.operation_lists) |key| {
        operation = operation ++ "'" ++ key ++ "', " ++
            "coalesce(operation.value -> '$." ++ key ++ "', json('[]')), ";
    }

    var object: []const u8 = "";

    for (provided_keys.values) |key| {
        object = object ++ "'" ++ key ++ "', manifest -> '$." ++ key ++ "', ";
    }

    for (provided_keys.lists) |key| {
        object = object ++ "'" ++ key ++ "', coalesce(manifest -> '$." ++ key ++ "', json('[]')), ";
    }

    break :blk "SELECT json_object(" ++ object ++
        "'operations', json((SELECT json_group_array(json_object(" ++
        operation[0 .. operation.len - 2] ++ ")) " ++
        "FROM json_each(manifest, '$.operations') AS operation))) " ++
        "FROM sandboxed_plugins WHERE name = ?1";
};

/// How long an installed plugin's manifest is, in bytes; 0 when there is no such plugin.
pub fn manifest_bytes(connection: *db.Db, name: []const u8) Error!u32 {
    std.debug.assert(name.len > 0);
    std.debug.assert(name.len <= sandboxed_plugin.name_len_max);

    var select = try connection.prepare(
        "SELECT length(manifest) FROM sandboxed_plugins WHERE name = ?1",
    );
    defer select.finalize();

    try select.bind_text(1, name);

    if (!try select.step()) {
        return 0;
    }

    return @intCast(select.read_int());
}

/// Every installed plugin, by name.
pub fn list(connection: *db.Db, arena: std.mem.Allocator) Error![]Row {
    std.debug.assert(list_max > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare(select_row ++ " ORDER BY name LIMIT ?1");
    defer select.finalize();

    try select.bind_int(1, list_max);

    var rows: std.ArrayList(Row) = .empty;

    while (try select.step()) {
        std.debug.assert(rows.items.len < list_max);
        rows.append(arena, try select.read(Row, arena)) catch return error.OutOfMemory;
    }

    return rows.items;
}

/// An installed plugin as what it needs sees it: its name, whether it runs, and its
/// `depends_on` as JSON, read without its whole manifest.
pub const Needs = struct {
    name: []const u8,
    enabled: bool,
    depends_on: []const u8,
};

/// Every installed plugin's needs, by name.
pub fn needs(connection: *db.Db, arena: std.mem.Allocator) Error![]Needs {
    std.debug.assert(list_max > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare("SELECT name, enabled, " ++
        "COALESCE(json_extract(manifest, '$.depends_on'), '[]') FROM sandboxed_plugins " ++
        "ORDER BY name LIMIT ?1");
    defer select.finalize();

    try select.bind_int(1, list_max);

    var rows: std.ArrayList(Needs) = .empty;

    while (try select.step()) {
        std.debug.assert(rows.items.len < list_max);
        rows.append(arena, try select.read(Needs, arena)) catch return error.OutOfMemory;
    }

    return rows.items;
}

/// Plugins that are not translation plugins: a translation plugin's manifest names what it
/// translates.
const not_translation = " WHERE COALESCE(json_extract(manifest, '$.translates'), '') = ''";

/// The installed plugins by name, `limit` of them from `offset`, translation plugins left
/// out: they are listed apart (`translations`).
pub fn page(connection: *db.Db, arena: std.mem.Allocator, offset: u32, limit: u32) Error![]Row {
    std.debug.assert(limit > 0 and limit <= list_max);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare(select_row ++ not_translation ++
        " ORDER BY name LIMIT ?1 OFFSET ?2");
    defer select.finalize();

    try select.bind_int(1, limit);
    try select.bind_int(2, offset);

    var rows: std.ArrayList(Row) = .empty;

    while (try select.step()) {
        std.debug.assert(rows.items.len < limit);
        rows.append(arena, try select.read(Row, arena)) catch return error.OutOfMemory;
    }

    return rows.items;
}

/// How many plugins `page` lists: translation plugins left out.
pub fn count(connection: *db.Db) Error!u32 {
    std.debug.assert(list_max > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare("SELECT COUNT(*) FROM sandboxed_plugins" ++
        not_translation);
    defer select.finalize();

    std.debug.assert(try select.step());

    return @intCast(@max(0, select.read_int()));
}

/// How many plugins are installed, translation plugins included.
pub fn count_all(connection: *db.Db) Error!u32 {
    std.debug.assert(list_max > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare("SELECT COUNT(*) FROM sandboxed_plugins");
    defer select.finalize();

    std.debug.assert(try select.step());

    return @intCast(@max(0, select.read_int()));
}

/// An installed plugin by name, and the summary its name for people opens.
pub const Named = struct {
    name: []const u8,
    summary: []const u8,
};

/// Every installed plugin that is not a translation plugin, by name.
pub fn plugins_named(connection: *db.Db, arena: std.mem.Allocator) Error![]Named {
    std.debug.assert(list_max > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare("SELECT name, " ++
        "COALESCE(json_extract(manifest, '$.summary'), '') FROM sandboxed_plugins" ++
        not_translation ++ " ORDER BY name LIMIT ?1");
    defer select.finalize();

    try select.bind_int(1, list_max);

    var rows: std.ArrayList(Named) = .empty;

    while (try select.step()) {
        std.debug.assert(rows.items.len < list_max);
        rows.append(arena, try select.read(Named, arena)) catch return error.OutOfMemory;
    }

    return rows.items;
}

/// An installed translation plugin: what it translates, into what, and whether it runs.
pub const Translation = struct {
    name: []const u8,
    version: []const u8,
    translates: []const u8,
    locale: []const u8,
    enabled: bool,
    /// Its module's, by which its file is named.
    hash: []const u8,
};

/// Every installed translation plugin, by name.
pub fn translations(connection: *db.Db, arena: std.mem.Allocator) Error![]Translation {
    std.debug.assert(list_max > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare("SELECT name, version, " ++
        "json_extract(manifest, '$.translates'), " ++
        "COALESCE(json_extract(manifest, '$.locale'), ''), enabled, hash FROM sandboxed_plugins " ++
        "WHERE COALESCE(json_extract(manifest, '$.translates'), '') <> '' " ++
        "ORDER BY name LIMIT ?1");
    defer select.finalize();

    try select.bind_int(1, list_max);

    var rows: std.ArrayList(Translation) = .empty;

    while (try select.step()) {
        std.debug.assert(rows.items.len < list_max);
        rows.append(arena, try select.read(Translation, arena)) catch return error.OutOfMemory;
    }

    return rows.items;
}

/// What changes whenever a plugin is added, changed, enabled or removed: for a process that
/// loaded them to know it should load them again.
pub const Stamp = struct {
    count: i64,
    latest: i64,
    enabled: i64,
};

pub fn stamp(connection: *db.Db) Error!Stamp {
    std.debug.assert(list_max > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare(
        "SELECT COUNT(*), COALESCE(MAX(updated_at), 0), COALESCE(SUM(enabled), 0) " ++
            "FROM sandboxed_plugins",
    );
    defer select.finalize();

    std.debug.assert(try select.step());

    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();

    return select.read(Stamp, arena_state.allocator());
}

/// Inserts a plugin, or replaces every column of the one by that name.
pub fn put(connection: *db.Db, row: Row) Error!void {
    std.debug.assert(row.name.len > 0);
    std.debug.assert(row.hash.len > 0);

    var statement = try connection.prepare(
        "INSERT INTO sandboxed_plugins (name, version, hash, manifest, enabled, granted, " ++
            "denied, grants, next_version, next_hash, next_manifest, previous_version, " ++
            "previous_hash, previous_manifest, installed_at, updated_at) VALUES " ++
            "(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16) " ++
            "ON CONFLICT (name) DO UPDATE SET version = excluded.version, " ++
            "hash = excluded.hash, manifest = excluded.manifest, enabled = excluded.enabled, " ++
            "granted = excluded.granted, denied = excluded.denied, " ++
            "grants = excluded.grants, next_version = excluded.next_version, " ++
            "next_hash = excluded.next_hash, next_manifest = excluded.next_manifest, " ++
            "previous_version = excluded.previous_version, " ++
            "previous_hash = excluded.previous_hash, " ++
            "previous_manifest = excluded.previous_manifest, updated_at = excluded.updated_at",
    );
    defer statement.finalize();

    try statement.bind_text(1, row.name);
    try statement.bind_text(2, row.version);
    try statement.bind_text(3, row.hash);
    try statement.bind_text(4, row.manifest);
    try statement.bind_int(5, @intFromBool(row.enabled));
    try statement.bind_text(6, row.granted);
    try statement.bind_text(7, row.denied);
    try statement.bind_text(8, row.grants);
    try statement.bind_optional_text(9, row.next_version);
    try statement.bind_optional_text(10, row.next_hash);
    try statement.bind_optional_text(11, row.next_manifest);
    try statement.bind_optional_text(12, row.previous_version);
    try statement.bind_optional_text(13, row.previous_hash);
    try statement.bind_optional_text(14, row.previous_manifest);
    try statement.bind_int(15, row.installed_at);
    try statement.bind_int(16, row.updated_at);
    try statement.exec();
}

pub fn delete(connection: *db.Db, name: []const u8) Error!void {
    std.debug.assert(name.len > 0);
    std.debug.assert(name.len <= sandboxed_plugin.name_len_max);

    var statement = try connection.prepare("DELETE FROM sandboxed_plugins WHERE name = ?1");
    defer statement.finalize();

    try statement.bind_text(1, name);
    try statement.exec();

    if (connection.changes() == 0) {
        return error.NotFound;
    }
}

/// Whether a plugin named `name` is installed, enabled or not.
pub fn installed(connection: *db.Db, name: []const u8) Error!bool {
    std.debug.assert(name.len > 0);
    std.debug.assert(name.len <= sandboxed_plugin.name_len_max);

    var select = try connection.prepare("SELECT 1 FROM sandboxed_plugins WHERE name = ?1");
    defer select.finalize();

    try select.bind_text(1, name);

    return select.step();
}

test "put inserts then replaces, list sees it, delete removes it" {
    var fixture: db.testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var row: Row = .{
        .name = "greeter",
        .version = "0.1.0",
        .hash = "aa",
        .manifest = "{}",
        .enabled = false,
        .granted = "[]",
        .denied = "[]",
        .grants = "[]",
        .next_version = null,
        .next_hash = null,
        .next_manifest = null,
        .previous_version = null,
        .previous_hash = null,
        .previous_manifest = null,
        .installed_at = 1,
        .updated_at = 1,
    };

    try put(&fixture.connection, row);
    row.next_hash = "bb";
    row.enabled = true;
    row.updated_at = 2;
    try put(&fixture.connection, row);

    const stored = (try get(&fixture.connection, arena, "greeter")).?;

    try std.testing.expectEqualStrings("bb", stored.next_hash.?);
    try std.testing.expect(stored.enabled);
    try std.testing.expect(stored.previous_hash == null);
    try std.testing.expectEqual(@as(i64, 1), stored.installed_at);
    try std.testing.expectEqual(@as(u32, 1), try count(&fixture.connection));
    try std.testing.expectEqual(@as(usize, 1), (try list(&fixture.connection, arena)).len);

    try delete(&fixture.connection, "greeter");
    try std.testing.expectError(error.NotFound, delete(&fixture.connection, "greeter"));
    try std.testing.expect(try get(&fixture.connection, arena, "greeter") == null);
}

test "a row read for a move leaves the manifest before out, and the rest as stored" {
    var fixture: db.testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try put(&fixture.connection, .{
        .name = "greeter",
        .version = "0.2.0",
        .hash = "bb",
        .manifest = "{\"now\":1}",
        .enabled = true,
        .granted = "[]",
        .denied = "[]",
        .grants = "[]",
        .next_version = "0.3.0",
        .next_hash = "cc",
        .next_manifest = "{\"next\":1}",
        .previous_version = "0.1.0",
        .previous_hash = "aa",
        .previous_manifest = "{\"before\":1}",
        .installed_at = 1,
        .updated_at = 2,
    });

    const moving = (try get_moving(&fixture.connection, arena, "greeter")).?;

    try std.testing.expect(moving.previous_manifest == null);
    try std.testing.expectEqualStrings("aa", moving.previous_hash.?);
    try std.testing.expectEqualStrings("{\"now\":1}", moving.manifest);
    try std.testing.expectEqualStrings("{\"next\":1}", moving.next_manifest.?);
    try std.testing.expect(try get_moving(&fixture.connection, arena, "absent") == null);
    try std.testing.expectEqualStrings(
        "{\"before\":1}",
        (try get(&fixture.connection, arena, "greeter")).?.previous_manifest.?,
    );
}

test "what a plugin provides and uses is read without its words" {
    var fixture: db.testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try put(&fixture.connection, .{
        .name = "greeter",
        .version = "0.2.0",
        .hash = "bb",
        .manifest =
        \\{"format":1,"name":"greeter","version":"0.2.0","summary":"Says hello",
        \\"operations":[{"name":"greet","kind":"command","description":"Greets someone",
        \\"input":[{"kind":"string"}],"input_shape":3}],"depends_on":["people"]}
        ,
        .enabled = true,
        .granted = "[]",
        .denied = "[]",
        .grants = "[]",
        .next_version = null,
        .next_hash = null,
        .next_manifest = null,
        .previous_version = null,
        .previous_hash = null,
        .previous_manifest = null,
        .installed_at = 1,
        .updated_at = 2,
    });

    const side = (try provided_of(&fixture.connection, arena, "greeter")).?;

    try std.testing.expect(std.mem.indexOf(u8, side, "Says hello") == null);
    try std.testing.expect(std.mem.indexOf(u8, side, "Greets someone") == null);
    try std.testing.expect(std.mem.indexOf(u8, side, "\"input\":[{\"kind\":\"string\"}]") != null);
    try std.testing.expect(std.mem.indexOf(u8, side, "\"input_shape\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, side, "\"output\":[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, side, "\"depends_on\":[\"people\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, side, "\"shapes\":[]") != null);
    try std.testing.expect(try provided_of(&fixture.connection, arena, "absent") == null);
}
