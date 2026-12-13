const std = @import("std");
const db = @import("../lib/db.zig");
const access = @import("../model/access.zig");
const next_id = @import("next_id.zig");
const ids = @import("../lib/id.zig");

/// One row: a record or a file (`target`) open to `who` while `status` is live.
pub const Row = struct {
    id: []const u8,
    target: []const u8,
    who: []const u8,
    status: []const u8,
    created_at: i64,
    updated_at: i64,
};

/// Whether `r` (a row of `records`) is open to the reader whose who keys are the list
/// bound at the first placeholder, the live statuses the list at the second, and what
/// plugins' rules opened the list at the third (`rule:<name> <record id>` each).
/// Open when its type's default names a field holding the reader's id (`field:<name>`: the
/// record names its reader, whatever its rows say), else by the record's own rows when it
/// has any, else by its type's default (`public`, or a who the definition's `access` lists).
/// Placeholders are positional: `.{ keys, live, opened }`.
pub const open_clause =
    "(EXISTS (SELECT 1 FROM type_access fe, " ++
    "record_values v WHERE fe.type_id = r.type_id AND fe.who LIKE 'field:%' " ++
    "AND v.record = r.id AND v.slot = 'live' AND v.field = substr(fe.who, 7) " ++
    "AND ('person:' || v.value) IN (SELECT value FROM carray(?{0d}))) " ++
    "OR CASE WHEN EXISTS (SELECT 1 FROM access a WHERE a.target = r.id) " ++
    "THEN EXISTS (SELECT 1 FROM access a WHERE a.target = r.id " ++
    "AND a.status IN (SELECT value FROM carray(?{1d})) " ++
    "AND (a.who IN (SELECT value FROM carray(?{0d})) " ++
    "OR (a.who || ' ' || r.id) IN (SELECT value FROM carray(?{2d})))) " ++
    "ELSE EXISTS (SELECT 1 FROM content_types d WHERE d.id = r.type_id AND (d.public = 1 " ++
    "OR EXISTS (SELECT 1 FROM type_access e WHERE e.type_id = d.id " ++
    "AND (e.who IN (SELECT value FROM carray(?{0d})) " ++
    "OR (e.who || ' ' || r.id) IN (SELECT value FROM carray(?{2d})))))) END)";

/// The pairs a rule's answers bind into `open_clause`: `rule:<name> <record id>`.
pub fn opened_pair(
    arena: std.mem.Allocator,
    rule: []const u8,
    id: []const u8,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(rule.len > 0);
    std.debug.assert(id.len > 0);

    return std.mem.concat(arena, u8, &.{ access.rule_prefix, rule, " ", id });
}

/// The records of the types in `types` (or the one record `id`) whose rows or type
/// default name a rule, with the rule's name: what the reader's rules are asked about
/// before a read. Rows only when live; a record with rows of its own leaves its type's
/// default aside.
pub const Named = struct {
    rule: []const u8,
    id: []const u8,
};

pub fn named_rules(
    connection: *db.Db,
    arena: std.mem.Allocator,
    types: ?[]const []const u8,
    id: ?[]const u8,
    live: []const []const u8,
) db.Error![]Named {
    std.debug.assert(types != null or id != null);
    std.debug.assert(live.len > 0);

    const of_types = "r.type_id IN (SELECT value FROM carray(?1))";
    var select = if (id != null)
        try connection.prepare(comptime named_sql("r.id = ?1"))
    else
        try connection.prepare(comptime named_sql(of_types));
    defer select.finalize();

    if (id) |one| {
        try select.bind_text(1, one);
    } else {
        try select.bind_texts(1, types.?);
    }

    try select.bind_texts(2, live);

    var found: std.ArrayList(Named) = .empty;

    while (try select.step()) {
        found.append(arena, try select.read(Named, arena)) catch return error.OutOfMemory;
    }

    return found.items;
}

fn named_sql(comptime which: []const u8) []const u8 {
    comptime std.debug.assert(which.len > 0);

    return "SELECT substr(a.who, 6) AS rule, r.id AS id FROM access a CROSS JOIN records r " ++
        "ON r.id = a.target WHERE a.who LIKE 'rule:%' " ++
        "AND a.status IN (SELECT value FROM carray(?2)) AND " ++ which ++
        " UNION SELECT substr(e.who, 6), r.id FROM records r JOIN content_types d " ++
        "ON d.id = r.type_id JOIN type_access e ON e.type_id = d.id " ++
        "WHERE e.who LIKE 'rule:%' AND " ++ which ++
        " AND NOT EXISTS (SELECT 1 FROM access a WHERE a.target = r.id)";
}

/// A static rule's kept answers about `ids`: those it opened and those it closed, so a read
/// asks the plugin only about the rest. Kept until the plugin says its answers changed.
pub fn kept_answers(
    connection: *db.Db,
    arena: std.mem.Allocator,
    rule: []const u8,
    asked_ids: []const []const u8,
) db.Error![]Answer {
    std.debug.assert(rule.len > 0);
    std.debug.assert(asked_ids.len > 0);

    var select = try connection.prepare(
        "SELECT target AS id, open FROM access_answers WHERE rule = ?1 " ++
            "AND target IN (SELECT value FROM carray(?2))",
    );
    defer select.finalize();

    try select.bind_text(1, rule);
    try select.bind_texts(2, asked_ids);

    var found: std.ArrayList(Answer) = .empty;

    while (try select.step()) {
        const raw = try select.read(struct {
            id: []const u8,
            open: i64,
        }, arena);

        found.append(arena, .{
            .id = raw.id,
            .open = raw.open != 0,
        }) catch return error.OutOfMemory;
    }

    return found.items;
}

pub const Answer = struct {
    id: []const u8,
    open: bool,
};

/// Keeps a static rule's answer about one record.
pub fn keep_answer(
    connection: *db.Db,
    rule: []const u8,
    id: []const u8,
    open: bool,
    now_ms: i64,
) db.Error!void {
    std.debug.assert(rule.len > 0 and id.len > 0);
    std.debug.assert(now_ms >= 0);

    var upsert = try connection.prepare(
        "INSERT INTO access_answers (rule, target, open, answered_at) VALUES (?1, ?2, ?3, ?4) " ++
            "ON CONFLICT (rule, target) DO UPDATE SET open = excluded.open, " ++
            "answered_at = excluded.answered_at",
    );
    defer upsert.finalize();

    try upsert.bind_text(1, rule);
    try upsert.bind_text(2, id);
    try upsert.bind_int(3, @intFromBool(open));
    try upsert.bind_int(4, now_ms);
    try upsert.exec();
}

/// A static rule's kept answers gone: it is asked again on the next read.
pub fn forget_answers(connection: *db.Db, rule: []const u8) db.Error!u32 {
    std.debug.assert(rule.len > 0);
    std.debug.assert(rule.len <= access.who_len_max);

    var delete = try connection.prepare("DELETE FROM access_answers WHERE rule = ?1");
    defer delete.finalize();

    try delete.bind_text(1, rule);
    try delete.exec();

    return connection.changes();
}

/// A new row's id, after the latest made in the same millisecond.
pub fn new_id(
    connection: *db.Db,
    io: std.Io,
    arena: std.mem.Allocator,
    now_ms: i64,
) db.Error![]const u8 {
    std.debug.assert(now_ms >= 0);
    std.debug.assert(ids.len > 0);

    var buffer: [ids.len]u8 = undefined;
    const made = try next_id.next("access", connection, io, now_ms, &buffer);

    return arena.dupe(u8, made) catch error.OutOfMemory;
}

/// Opens `target` to `who` with `status`, or, when a row for them is there, sets its
/// status. Answers the row's id.
pub fn put(
    connection: *db.Db,
    arena: std.mem.Allocator,
    row: Row,
) db.Error![]const u8 {
    std.debug.assert(row.id.len > 0 and row.target.len > 0);
    std.debug.assert(access.valid_who(row.who));

    var upsert = try connection.prepare(
        "INSERT INTO access (id, target, who, status, created_at, updated_at) " ++
            "VALUES (?1, ?2, ?3, ?4, ?5, ?5) ON CONFLICT (target, who) DO UPDATE SET " ++
            "status = excluded.status, updated_at = excluded.updated_at RETURNING id",
    );
    defer upsert.finalize();

    try upsert.bind_text(1, row.id);
    try upsert.bind_text(2, row.target);
    try upsert.bind_text(3, row.who);
    try upsert.bind_text(4, row.status);
    try upsert.bind_int(5, row.updated_at);

    if (!try upsert.step()) {
        return error.Sqlite;
    }

    const kept = try upsert.read(struct {
        id: []const u8,
    }, arena);

    std.debug.assert(kept.id.len > 0);

    return kept.id;
}

pub fn get(connection: *db.Db, arena: std.mem.Allocator, id: []const u8) db.Error!?Row {
    // A caller's text: no row is kept under an empty key or one longer than any.
    if (id.len == 0 or id.len > 128) {
        return null;
    }

    std.debug.assert(id.len > 0);
    std.debug.assert(id.len <= 128);

    var select = try connection.prepare(
        "SELECT id, target, who, status, created_at, updated_at FROM access WHERE id = ?1",
    );
    defer select.finalize();

    try select.bind_text(1, id);

    if (!try select.step()) {
        return null;
    }

    return try select.read(Row, arena);
}

/// The rows of one record or file, oldest first.
pub fn of(connection: *db.Db, arena: std.mem.Allocator, target: []const u8) db.Error![]Row {
    std.debug.assert(target.len > 0);
    std.debug.assert(access.rows_max > 0);

    var select = try connection.prepare(
        "SELECT id, target, who, status, created_at, updated_at FROM access " ++
            "WHERE target = ?1 ORDER BY created_at, id LIMIT " ++
            std.fmt.comptimePrint("{d}", .{access.rows_max}),
    );
    defer select.finalize();

    try select.bind_text(1, target);

    var rows: std.ArrayList(Row) = .empty;

    while (try select.step()) {
        rows.append(arena, try select.read(Row, arena)) catch return error.OutOfMemory;
    }

    std.debug.assert(rows.items.len <= access.rows_max);

    return rows.items;
}

pub fn count_of(connection: *db.Db, target: []const u8) db.Error!u32 {
    std.debug.assert(target.len > 0);
    std.debug.assert(target.len <= 128);

    var select = try connection.prepare(
        "SELECT count(*) AS count FROM access WHERE target = ?1",
    );
    defer select.finalize();

    try select.bind_text(1, target);
    _ = try select.step();

    var scratch: [64]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const row = try select.read(struct {
        count: i64,
    }, fixed.allocator());

    std.debug.assert(row.count >= 0);

    return @intCast(row.count);
}

pub fn set_status(
    connection: *db.Db,
    id: []const u8,
    status: []const u8,
    now_ms: i64,
) db.Error!bool {
    std.debug.assert(id.len > 0 and status.len > 0);
    std.debug.assert(now_ms >= 0);

    var update = try connection.prepare(
        "UPDATE access SET status = ?2, updated_at = ?3 WHERE id = ?1",
    );
    defer update.finalize();

    try update.bind_text(1, id);
    try update.bind_text(2, status);
    try update.bind_int(3, now_ms);
    try update.exec();

    return connection.changes() == 1;
}

pub fn remove(connection: *db.Db, id: []const u8) db.Error!bool {
    std.debug.assert(id.len > 0);
    std.debug.assert(id.len <= 128);

    var delete = try connection.prepare("DELETE FROM access WHERE id = ?1");
    defer delete.finalize();

    try delete.bind_text(1, id);
    try delete.exec();

    return connection.changes() == 1;
}

/// Every row of `target` gone: it follows its type's default again.
pub fn clear(connection: *db.Db, target: []const u8) db.Error!u32 {
    std.debug.assert(target.len > 0);
    std.debug.assert(target.len <= 128);

    var delete = try connection.prepare("DELETE FROM access WHERE target = ?1");
    defer delete.finalize();

    try delete.bind_text(1, target);
    try delete.exec();

    return connection.changes();
}

/// Whether the file `target` (a row of `media`) is open to the reader with `keys` when
/// the statuses in `live` are live: by its own rows when it has any, else by its own
/// flag (not private: anyone), else by its media type's `access` list.
pub fn file_opens(
    connection: *db.Db,
    target: []const u8,
    keys: []const []const u8,
    live: []const []const u8,
    opened: []const []const u8,
) db.Error!bool {
    std.debug.assert(target.len > 0);
    std.debug.assert(live.len > 0);

    var select = try connection.prepare(
        "SELECT 1 FROM media m JOIN records r ON r.id = m.record WHERE m.record = ?1 AND " ++
            "(CASE WHEN EXISTS (SELECT 1 FROM access a WHERE a.target = r.id) " ++
            "THEN EXISTS (SELECT 1 FROM access a WHERE a.target = r.id " ++
            "AND a.status IN (SELECT value FROM carray(?3)) " ++
            "AND (a.who IN (SELECT value FROM carray(?2)) " ++
            "OR (a.who || ' ' || r.id) IN (SELECT value FROM carray(?4)))) " ++
            "ELSE (m.private = 0 OR EXISTS (SELECT 1 FROM type_access e " ++
            "WHERE e.type_id = r.type_id " ++
            "AND (e.who IN (SELECT value FROM carray(?2)) " ++
            "OR (e.who || ' ' || r.id) IN (SELECT value FROM carray(?4))))) END)",
    );
    defer select.finalize();

    try select.bind_text(1, target);
    try select.bind_texts(2, keys);
    try select.bind_texts(3, live);
    try select.bind_texts(4, opened);

    return try select.step();
}

/// Whether any record of the type `type_id` has rows of its own: its records may be open to
/// some readers and not others whatever its default says.
pub fn type_has_rows(connection: *db.Db, type_id: []const u8) db.Error!bool {
    std.debug.assert(type_id.len > 0);
    std.debug.assert(type_id.len <= 128);

    var select = try connection.prepare("SELECT 1 FROM access_by_type WHERE type_id = ?1 LIMIT 1");
    defer select.finalize();

    try select.bind_text(1, type_id);

    return try select.step();
}

/// Whether a record of the type without rows of its own is open to the reader with `keys`:
/// to everyone, or to one of them.
pub fn type_opens(
    connection: *db.Db,
    type_id: []const u8,
    keys: []const []const u8,
) db.Error!bool {
    std.debug.assert(type_id.len > 0);
    std.debug.assert(type_id.len <= 128);

    var select = try connection.prepare("SELECT 1 FROM content_types d WHERE d.id = ?1 " ++
        "AND (d.public = 1 OR EXISTS (SELECT 1 FROM type_access e WHERE e.type_id = d.id " ++
        "AND e.who IN (SELECT value FROM carray(?2))))");
    defer select.finalize();

    try select.bind_text(1, type_id);
    try select.bind_texts(2, keys);

    return try select.step();
}

/// Whether any record of the type may be open to a reader for what it holds (`field:`) or
/// for a plugin's answer about it (`rule:`): its default alone does not say.
pub fn type_asks_each(connection: *db.Db, type_id: []const u8) db.Error!bool {
    std.debug.assert(type_id.len > 0);
    std.debug.assert(type_id.len <= 128);

    var select = try connection.prepare("SELECT 1 FROM type_access WHERE type_id = ?1 " ++
        "AND (who LIKE 'field:%' OR who LIKE 'rule:%') LIMIT 1");
    defer select.finalize();

    try select.bind_text(1, type_id);

    return try select.step();
}

/// Every who the type `type_id` names: its default's and its records' rows', each once.
/// A page reading the type depends on who reads it unless these are rules answering every
/// visitor the same.
pub fn named_by_type(
    connection: *db.Db,
    arena: std.mem.Allocator,
    type_id: []const u8,
) db.Error![]const []const u8 {
    std.debug.assert(type_id.len > 0);
    std.debug.assert(type_id.len <= 128);

    var select = try connection.prepare(
        "SELECT e.who AS who FROM type_access e " ++
            "WHERE e.type_id = ?1 UNION SELECT who FROM access_by_type WHERE type_id = ?1",
    );
    defer select.finalize();

    try select.bind_text(1, type_id);

    return whos_of(&select, arena);
}

/// Every who one record is open to by: its own rows', else its type's default.
pub fn named_by_record(
    connection: *db.Db,
    arena: std.mem.Allocator,
    id: []const u8,
) db.Error![]const []const u8 {
    std.debug.assert(id.len > 0);
    std.debug.assert(id.len <= 128);

    var select = try connection.prepare(
        "SELECT a.who AS who FROM access a WHERE a.target = ?1 UNION " ++
            "SELECT e.who FROM records r JOIN type_access e ON e.type_id = r.type_id " ++
            "WHERE r.id = ?1 " ++
            "AND NOT EXISTS (SELECT 1 FROM access a WHERE a.target = r.id)",
    );
    defer select.finalize();

    try select.bind_text(1, id);

    return whos_of(&select, arena);
}

fn whos_of(select: *db.Statement, arena: std.mem.Allocator) db.Error![]const []const u8 {
    std.debug.assert(access.rows_max > 0);

    var found: std.ArrayList([]const u8) = .empty;

    while (try select.step()) {
        const row = try select.read(struct {
            who: []const u8,
        }, arena);

        found.append(arena, row.who) catch return error.OutOfMemory;
    }

    return found.items;
}

/// Whether the record `target` is open to the reader with `keys` (their who keys)
/// when the statuses in `live` are live.
pub fn opens(
    connection: *db.Db,
    target: []const u8,
    keys: []const []const u8,
    live: []const []const u8,
    opened: []const []const u8,
) db.Error!bool {
    std.debug.assert(target.len > 0);
    std.debug.assert(live.len > 0);

    const clause = std.fmt.comptimePrint(open_clause, .{ 2, 3, 4 });
    var select = try connection.prepare("SELECT 1 FROM records r WHERE r.id = ?1 AND " ++
        clause);
    defer select.finalize();

    try select.bind_text(1, target);
    try select.bind_texts(2, keys);
    try select.bind_texts(3, live);
    try select.bind_texts(4, opened);

    return try select.step();
}

const testing_rows = struct {
    fn seed(connection: *db.Db) !void {
        std.debug.assert(connection.transaction_depth == 0);

        try connection.exec(
            \\INSERT INTO content_types (id, handle, name, icon, public, system, editor,
            \\    editor_config, definition, created_at, updated_at)
            \\VALUES ('t_post', 'post', 'Post', '', 1, 0, 'form', '{}',
            \\    '{"handle":"post","name":"Post","public":true,"fields":[]}', 1, 1),
            \\  ('t_lesson', 'lesson', 'Lesson', '', 0, 0, 'form', '{}',
            \\    '{"handle":"lesson","name":"Lesson","access":["role:member"],"fields":[]}', 1, 1),
            \\  ('t_cert', 'cert', 'Cert', '', 0, 0, 'form', '{}',
            \\    '{"handle":"cert","name":"Cert","fields":[]}', 1, 1);
            \\INSERT INTO records (id, type_id, status, changed, version, created_at, updated_at)
            \\VALUES ('p1', 't_post', 'published', 0, 1, 1, 1),
            \\  ('p2', 't_post', 'published', 0, 1, 1, 1),
            \\  ('l1', 't_lesson', 'published', 0, 1, 1, 1),
            \\  ('c1', 't_cert', 'published', 0, 1, 1, 1);
        );
    }
};

test "a record without rows follows its type; with rows, only a live row matching opens it" {
    var fixture: db.testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const connection = &fixture.connection;
    const live: []const []const u8 = &.{"active"};
    const nobody: []const []const u8 = &.{"anyone"};
    const member: []const []const u8 = &.{ "anyone", "signed_in", "person:u1", "role:member" };

    try testing_rows.seed(connection);

    try std.testing.expect(try opens(connection, "p1", nobody, live, &.{}));
    try std.testing.expect(!try opens(connection, "l1", nobody, live, &.{}));
    try std.testing.expect(try opens(connection, "l1", member, live, &.{}));
    try std.testing.expect(!try opens(connection, "c1", member, live, &.{}));

    const id = try put(connection, arena, .{
        .id = "a1",
        .target = "p2",
        .who = "role:member",
        .status = access.scheduled,
        .created_at = 5,
        .updated_at = 5,
    });

    try std.testing.expectEqualStrings("a1", id);
    try std.testing.expect(!try opens(connection, "p2", nobody, live, &.{}));
    try std.testing.expect(!try opens(connection, "p2", member, live, &.{}));
    try std.testing.expect(try set_status(connection, "a1", access.active, 6));
    try std.testing.expect(try opens(connection, "p2", member, live, &.{}));

    const again = try put(connection, arena, .{
        .id = "a2",
        .target = "p2",
        .who = "role:member",
        .status = access.revoked,
        .created_at = 7,
        .updated_at = 7,
    });

    try std.testing.expectEqualStrings("a1", again);
    try std.testing.expect(!try opens(connection, "p2", member, live, &.{}));
    try std.testing.expectEqual(@as(u32, 1), try count_of(connection, "p2"));
    try std.testing.expectEqualStrings("revoked", (try get(connection, arena, "a1")).?.status);
    try std.testing.expectEqual(@as(u32, 1), try clear(connection, "p2"));
    try std.testing.expect(try opens(connection, "p2", nobody, live, &.{}));
}

test "a person row opens one record to one account; removing it closes it again" {
    var fixture: db.testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const connection = &fixture.connection;
    const live: []const []const u8 = &.{"active"};

    try testing_rows.seed(connection);

    _ = try put(connection, arena, .{
        .id = "a1",
        .target = "c1",
        .who = "person:u1",
        .status = access.active,
        .created_at = 1,
        .updated_at = 1,
    });

    try std.testing.expect(try opens(connection, "c1", &.{ "anyone", "person:u1" }, live, &.{}));
    try std.testing.expect(!try opens(connection, "c1", &.{ "anyone", "person:u2" }, live, &.{}));
    try std.testing.expectEqual(@as(usize, 1), (try of(connection, arena, "c1")).len);
    try std.testing.expect(try remove(connection, "a1"));
    try std.testing.expect(!try remove(connection, "a1"));
    try std.testing.expect(!try opens(connection, "c1", &.{ "anyone", "person:u1" }, live, &.{}));
}
