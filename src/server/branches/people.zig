//! A copy of the project is signed in to by production's people, as production's people:
//! production vouches for whoever it hands over (`branch switch`), and the copy finds
//! them by email. So a copy's accounts are always production's. A copy made here is the
//! whole database, so it has them from the start. A branch sent up from a computer
//! (`publr push`) carries the folder's accounts, often only a local admin that production
//! never had: they are replaced by production's (`replace`), whatever Publr sent them. A
//! copy made earlier takes in anyone added to production since, and what is new of those it
//! has, as they are handed over (`bring`).
//!
//! A person comes with everything that is theirs (Dawid, 2026-11-27: a copy is the site
//! verbatim): their account, roles, user types, sign-in links and profile fields, their
//! sessions and devices (whoever is signed in on production is signed in on the copy),
//! their saved views, defaults and rail pins, their AI conversations and their removals,
//! each with what hangs from it, and the search text of their profile. `owned` names every
//! such table; its test fails when Publr's schema gains a table keyed by a person that it
//! does not name. Content never depends on an account (who wrote a record is kept as text).
//!
//! The one place a plugin writes core's own tables with SQL, an allowed exception for this
//! built-in plugin: a copy's database and production's opened through
//! `Databases`. Its tests run it on databases made as Publr makes a site's today,
//! so a change to those tables fails them.
const std = @import("std");
const Databases = @import("../../publr/extend/database.zig").Databases;
const testing = @import("../../publr/testing.zig");

const Database = @import("../../publr/extend/database.zig").Database;

/// A table holding a person's own rows: `key` names whose a row is, a row of `of` (`users`,
/// or a table that is itself a person's). Copied once the copy holds the row `key` names.
pub const Owned = struct {
    table: []const u8,
    key: []const u8 = "user_id",
    of: []const u8 = "users",
    /// Another column naming a row the copy must hold too.
    also: ?Also = null,
};

pub const Also = struct {
    key: []const u8,
    table: []const u8,
    column: []const u8,
};

/// Every table keyed by a person, each after the one it hangs from.
pub const owned = [_]Owned{
    .{
        .table = "user_roles",
        // Only roles the copy has: a role is the copy's own definition.
        .also = .{
            .key = "role",
            .table = "roles",
            .column = "name",
        },
    },
    .{
        .table = "user_types",
    },
    .{
        .table = "identities",
    },
    .{
        .table = "user_values",
        .key = "record",
    },
    .{
        .table = "sessions",
    },
    .{
        .table = "devices",
    },
    .{
        .table = "device_requests",
    },
    .{
        .table = "views",
    },
    .{
        .table = "person_keys",
    },
    .{
        .table = "vault_members",
    },
    .{
        .table = "role_key_holders",
    },
    .{
        .table = "role_key_next",
    },
    .{
        .table = "rail_pins",
    },
    .{
        .table = "default_views",
        .also = .{
            .key = "type_id",
            .table = "content_types",
            .column = "id",
        },
    },
    .{
        .table = "ai_conversations",
    },
    .{
        .table = "ai_steps",
        .key = "conversation_id",
        .of = "ai_conversations",
    },
    .{
        .table = "ai_pictures",
        .key = "conversation_id",
        .of = "ai_conversations",
    },
    .{
        .table = "ai_activity",
        .key = "conversation_id",
        .of = "ai_conversations",
    },
    .{
        .table = "ai_browsers",
        .key = "conversation_id",
        .of = "ai_conversations",
    },
    .{
        .table = "removals",
    },
    .{
        .table = "removal_items",
        .key = "removal_id",
        .of = "removals",
    },
    .{
        .table = "approvals",
    },
    .{
        .table = "agent_sessions",
    },
    .{
        .table = "approval_items",
        .key = "approval_id",
        .of = "approvals",
    },
};

/// A person's search text, made from their profile fields: no foreign key, so it is cleared
/// and copied by hand, for the people this copy takes in (`newcomers`).
const search_table = "user_search";

const newcomers_made = "CREATE TEMP TABLE IF NOT EXISTS newcomers (id TEXT PRIMARY KEY)";
const newcomers_cleared = "DELETE FROM temp.newcomers";
/// The production accounts this copy is about to take in.
const newcomers_found = "INSERT INTO temp.newcomers SELECT id FROM production.users " ++
    "WHERE email NOT IN (SELECT email FROM main.users) " ++
    "AND id NOT IN (SELECT id FROM main.users)";
const users_added = "INSERT OR IGNORE INTO main.users SELECT * FROM production.users " ++
    "WHERE email NOT IN (SELECT email FROM main.users)";
const search_added = "INSERT INTO main." ++ search_table ++ " (text, record, slot, type_id, " ++
    "field) SELECT text, record, slot, type_id, field FROM production." ++ search_table ++
    " WHERE record IN (SELECT id FROM temp.newcomers)";

/// The statement copying one owned table's rows for the people the copy holds.
fn added_of(comptime table: Owned) [:0]const u8 {
    comptime std.debug.assert(table.table.len > 0);

    const also = if (table.also) |other|
        std.fmt.comptimePrint(" AND {s} IN (SELECT {s} FROM main.{s})", .{
            other.key,
            other.column,
            other.table,
        })
    else
        "";

    return std.fmt.comptimePrint(
        "INSERT OR IGNORE INTO main.{s} SELECT * FROM production.{s} " ++
            "WHERE {s} IN (SELECT id FROM main.{s}){s}",
        .{ table.table, table.table, table.key, table.of, also },
    );
}

/// The copy at `copy_db` with exactly production's people (at `production_db`).
pub fn replace(
    databases: Databases,
    arena: std.mem.Allocator,
    copy_db: []const u8,
    production_db: []const u8,
) !void {
    std.debug.assert(copy_db.len > 0);
    std.debug.assert(production_db.len > 0);

    const connection = try open(databases, arena, copy_db, production_db);
    defer connection.close(arena);

    try connection.run("BEGIN IMMEDIATE");
    errdefer connection.run("ROLLBACK") catch |err| std.log.warn("people: rollback: {t}", .{err});
    // Everything an account owns goes with it (`ON DELETE CASCADE`), but its search text.
    try connection.run("DELETE FROM main.users");
    try connection.run("DELETE FROM main." ++ search_table);
    try take(connection);
    try connection.run("COMMIT");
}

/// Production's people the copy at `copy_db` does not have yet, added beside its own, and
/// what is new of those it has: a session or a device made since, a conversation.
pub fn bring(
    databases: Databases,
    arena: std.mem.Allocator,
    copy_db: []const u8,
    production_db: []const u8,
) !void {
    std.debug.assert(copy_db.len > 0);
    std.debug.assert(production_db.len > 0);

    const connection = try open(databases, arena, copy_db, production_db);
    defer connection.close(arena);

    // Deferred, not IMMEDIATE: that would lock production too, whose server may be waiting
    // on this one with its own write open (`branch switch` asks this copy for a link). Only
    // the copy is written; production is only read.
    try connection.run("BEGIN");
    errdefer connection.run("ROLLBACK") catch |err| std.log.warn("people: rollback: {t}", .{err});
    try take(connection);
    try connection.run("COMMIT");
}

fn take(connection: Database) !void {
    std.debug.assert(owned.len > 0);

    try connection.run(newcomers_made);
    try connection.run(newcomers_cleared);
    try connection.run(newcomers_found);
    try connection.run(users_added);

    inline for (owned) |table| {
        try connection.run(comptime added_of(table));
    }

    try connection.run(search_added);
    try connection.run(newcomers_cleared);
}

/// The copy's database, production's attached beside it as `production`.
pub fn open(
    databases: Databases,
    arena: std.mem.Allocator,
    copy_db: []const u8,
    production_db: []const u8,
) !Database {
    std.debug.assert(copy_db.len > 0);
    std.debug.assert(production_db.len > 0);

    const connection = try databases.open(arena, try arena.dupeSentinel(u8, copy_db, 0));
    errdefer connection.close(arena);

    var attach = try connection.prepare("ATTACH DATABASE ? AS production", .{production_db});
    defer attach.finalize();

    // SQLite counts ATTACH as a read-only statement, which `run` refuses: stepped once.
    const row = try attach.step();

    std.debug.assert(!row);

    return connection;
}

pub fn count(connection: Database, comptime sql: []const u8) !i64 {
    comptime std.debug.assert(sql.len > 0);

    var select = try connection.prepare(sql, .{});
    defer select.finalize();

    _ = try select.step();

    return select.read_int();
}

/// A database made as Publr makes a new site's today, with an administrator role, a content
/// type and `rows` in it.
pub fn made(
    site: *testing.Site,
    arena: std.mem.Allocator,
    path: []const u8,
    comptime rows: [:0]const u8,
) !void {
    const connection = try site.new_database(arena, try arena.dupeSentinel(u8, path, 0));
    defer connection.close(arena);

    try connection.run("INSERT INTO roles (name, label, created_at, updated_at) " ++
        "VALUES ('admin', 'Administrator', 1, 1); " ++
        "INSERT INTO content_types (id, handle, name, icon, public, system, editor, " ++
        "editor_config, definition, created_at, updated_at) " ++
        "VALUES ('t1', 'post', 'Post', '', 1, 0, '', '{}', '{}', 1, 1)");
    try connection.run(rows);
}

pub fn opened(site: *testing.Site, arena: std.mem.Allocator, path: []const u8) !Database {
    return site.databases().open(arena, try arena.dupeSentinel(u8, path, 0));
}

/// Ada, with one row in every table a person owns.
const production_people = "INSERT INTO users (id, email, display_name, created_at, " ++
    "updated_at) VALUES ('cloud', 'ada@example.com', 'Ada', 1, 1); " ++
    "INSERT INTO user_roles (user_id, role) VALUES ('cloud', 'admin'), ('cloud', 'gone'); " ++
    "INSERT INTO user_types (user_id, user_type) VALUES ('cloud', 'customer'); " ++
    "INSERT INTO identities (provider, provider_id, user_id, email, created_at, " ++
    "last_used_at) VALUES ('github', '42', 'cloud', 'ada@example.com', 1, 1); " ++
    "INSERT INTO user_values (record, slot, type_id, field, ordinal, kind, value) " ++
    "VALUES ('cloud', 'live', 'user', 'bio', 0, 'text', 'Maths'); " ++
    "INSERT INTO user_search (text, record, slot, type_id, field) " ++
    "VALUES ('Maths', 'cloud', 'live', 'user', 'bio'); " ++
    "INSERT INTO sessions (id, secret_hash, user_id, expires_at, created_at) " ++
    "VALUES ('s1', x'00', 'cloud', 9, 1); " ++
    "INSERT INTO devices (id, secret_hash, user_id, name, scope, created_at, last_used_at) " ++
    "VALUES ('d1', x'00', 'cloud', 'Laptop', 'write', 1, 1); " ++
    "INSERT INTO device_requests (code_hash, user_code, name, scope, state, user_id, " ++
    "expires_at, created_at) VALUES (x'01', 'ABCD', 'Laptop', 'write', 'approved', " ++
    "'cloud', 9, 1); " ++
    "INSERT INTO views (id, user_id, name, query, created_at, updated_at) " ++
    "VALUES ('v1', 'cloud', 'Mine', '{}', 1, 1); " ++
    "INSERT INTO rail_pins (user_id, plugin, page, position, pinned_at) " ++
    "VALUES ('cloud', '', 'content', 0, 1); " ++
    "INSERT INTO default_views (user_id, type_id, query, updated_at) " ++
    "VALUES ('cloud', 't1', '{}', 1); " ++
    "INSERT INTO ai_conversations (id, user_id, prompt, provider, model, scope, state, " ++
    "created_at, updated_at) VALUES ('c1', 'cloud', 'Hi', 'p', 'm', 'read', 'done', 1, 1); " ++
    "INSERT INTO ai_steps (conversation_id, position, kind, summary, detail, at) " ++
    "VALUES ('c1', 0, 'call', 'Read', '{}', 1); " ++
    "INSERT INTO ai_pictures (conversation_id, asked, ordinal, media_key) " ++
    "VALUES ('c1', 0, 0, 'a.webp'); " ++
    "INSERT INTO ai_activity (conversation_id, doing, since) VALUES ('c1', 'reading', 1); " ++
    "INSERT INTO ai_browsers (conversation_id) VALUES ('c1'); " ++
    "INSERT INTO removals (id, user_id, state, created_at, updated_at) " ++
    "VALUES ('r1', 'cloud', 'done', 1, 1); " ++
    "INSERT INTO removal_items (removal_id, position, operation, input, label, state) " ++
    "VALUES ('r1', 0, 'record.delete', '{}', 'Post', 'done'); " ++
    "INSERT INTO approvals (id, user_id, device_id, state, created_at) " ++
    "VALUES ('a1', 'cloud', 'd1', 'approved', 1); " ++
    "INSERT INTO approval_items (approval_id, position, plugin, key, sentence, input, state) " ++
    "VALUES ('a1', 1, 'jobs', 'users.read', 'Read accounts', '{}', 'granted'); " ++
    "INSERT INTO agent_sessions (id, user_id, device_id, device_name, mode, started_at) " ++
    "VALUES ('w1', 'cloud', 'd1', 'Laptop', 'auto', 1); " ++
    "INSERT INTO person_keys (user_id, key_id, public_key, locked, credential, salt, " ++
    "created_at) VALUES ('cloud', 'k1', 'pk', 'this-browser', 'this-browser', " ++
    "'this-browser', 1); " ++
    "INSERT INTO vault_members (vault, instance, user_id, key_id, wrapped, added_by, " ++
    "added_at) VALUES ('chat.conversations', 'c1', 'cloud', 'k1', 'w', 'cloud', 1); " ++
    "INSERT INTO role_key_holders (role, user_id, key_id, wrapped, added_by, added_at) " ++
    "VALUES ('recruiting_recruiter', 'cloud', 'k1', 'w', 'cloud', 1); " ++
    "INSERT INTO role_key_next (role, user_id, key_id, wrapped, added_by, added_at) " ++
    "VALUES ('recruiting_recruiter', 'cloud', 'k1', 'w', 'cloud', 1)";

test "a pushed branch has production's people only; a copy takes in newcomers" {
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const io = std.testing.io;
    const root = try scratch.dir.realPathFileAlloc(io, ".", arena);
    const branch_path = try std.fs.path.join(arena, &.{ root, "branch.db" });
    const production_path = try std.fs.path.join(arena, &.{ root, "production.db" });
    var site: testing.Site = undefined;
    try site.init();
    defer site.deinit();

    try made(&site, arena, branch_path, "INSERT INTO users (id, email, display_name, " ++
        "created_at, updated_at) VALUES ('local', 'admin@publr.localhost', 'Admin', 1, 1); " ++
        "INSERT INTO user_search (text, record, slot, type_id, field) " ++
        "VALUES ('Local', 'local', 'live', 'user', 'bio')");
    try made(&site, arena, production_path, production_people);

    try replace(site.databases(), arena, branch_path, production_path);

    {
        const branch = try opened(&site, arena, branch_path);
        defer branch.close(arena);

        try std.testing.expectEqual(@as(i64, 1), try count(branch, "SELECT count(*) FROM users"));
        try std.testing.expectEqual(@as(i64, 0), try count(branch, "SELECT count(*) FROM " ++
            "users WHERE id = 'local'"));

        // Every table a person owns holds Ada's row (her role the branch has no definition
        // of left out), and her search text replaced the folder's.
        inline for (owned) |table| {
            const rows = try count(branch, "SELECT count(*) FROM " ++ table.table);

            std.testing.expectEqual(@as(i64, 1), rows) catch |err| {
                std.debug.print("{s} not copied\n", .{table.table});
                return err;
            };
        }

        try std.testing.expectEqual(@as(i64, 1), try count(branch, "SELECT count(*) FROM " ++
            "user_search WHERE record = 'cloud' AND text = 'Maths'"));
        try std.testing.expectEqual(@as(i64, 1), try count(branch, "SELECT count(*) FROM " ++
            "user_search"));
    }

    {
        const production = try opened(&site, arena, production_path);
        defer production.close(arena);

        try production.run("INSERT INTO users (id, email, display_name, created_at, " ++
            "updated_at) VALUES ('new', 'bo@example.com', 'Bo', 2, 2); " ++
            "INSERT INTO user_search (text, record, slot, type_id, field) " ++
            "VALUES ('Poems', 'new', 'live', 'user', 'bio'); " ++
            "INSERT INTO sessions (id, secret_hash, user_id, expires_at, created_at) " ++
            "VALUES ('s2', x'00', 'new', 9, 2), ('s3', x'00', 'cloud', 9, 2)");
    }

    try bring(site.databases(), arena, branch_path, production_path);
    try bring(site.databases(), arena, branch_path, production_path);

    const branch = try opened(&site, arena, branch_path);
    defer branch.close(arena);

    try std.testing.expectEqual(@as(i64, 2), try count(branch, "SELECT count(*) FROM users"));
    // Bo signed in on production is signed in here, and so is Ada's newer session; nobody's
    // search text is doubled.
    try std.testing.expectEqual(@as(i64, 3), try count(branch, "SELECT count(*) FROM sessions"));
    try std.testing.expectEqual(@as(i64, 2), try count(branch, "SELECT count(*) FROM " ++
        "user_search"));
}

test "every table keyed by a person in Publr's schema is copied with them" {
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const io = std.testing.io;
    const root = try scratch.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ root, "site.db" });
    var site: testing.Site = undefined;
    try site.init();
    defer site.deinit();

    const connection = try site.new_database(arena, try arena.dupeSentinel(u8, path, 0));
    defer connection.close(arena);

    const Key = struct {
        table: []const u8,
        target: []const u8,
        from: []const u8,
    };
    var keys: std.ArrayList(Key) = .empty;
    var select = try connection.prepare("SELECT m.name, f.\"table\", f.\"from\" " ++
        "FROM sqlite_master m JOIN pragma_foreign_key_list(m.name) f " ++
        "WHERE m.type = 'table' ORDER BY m.name, f.id", .{});
    defer select.finalize();

    while (try select.step()) {
        const row = try select.read(struct {
            name: []const u8,
            table: []const u8,
            from: []const u8,
        }, arena);

        try keys.append(arena, .{
            .table = row.name,
            .target = row.table,
            .from = row.from,
        });
    }

    try std.testing.expect(keys.items.len > 0);

    // A person's tables: those keyed by a person, then by one of those, to the end.
    var mine: std.ArrayList([]const u8) = .empty;

    try mine.append(arena, "users");

    var grew = true;

    while (grew) {
        grew = false;

        for (keys.items) |key| {
            if (has(mine.items, key.target) and !has(mine.items, key.table)) {
                try mine.append(arena, key.table);
                grew = true;
            }
        }
    }

    for (mine.items[1..]) |table| {
        const named = for (owned) |entry| {
            if (std.mem.eql(u8, entry.table, table)) break entry;
        } else {
            std.debug.print("{s} is keyed by a person and not copied with them\n", .{table});
            return error.TestUnexpectedResult;
        };

        // Each of its keys is the one it is copied by, or one it is checked against.
        for (keys.items) |key| {
            if (!std.mem.eql(u8, key.table, table)) {
                continue;
            }

            const by_owner = std.mem.eql(u8, key.from, named.key) and
                std.mem.eql(u8, key.target, named.of);
            const by_also = if (named.also) |also|
                std.mem.eql(u8, key.from, also.key) and std.mem.eql(u8, key.target, also.table)
            else
                false;

            if (!by_owner and !by_also) {
                std.debug.print("{s}.{s} is not checked\n", .{ table, key.from });
                return error.TestUnexpectedResult;
            }
        }
    }

    try std.testing.expectEqual(owned.len, mine.items.len - 1);
}

fn has(items: []const []const u8, wanted: []const u8) bool {
    std.debug.assert(wanted.len > 0);

    for (items) |item| {
        if (std.mem.eql(u8, item, wanted)) {
            return true;
        }
    }

    return false;
}
