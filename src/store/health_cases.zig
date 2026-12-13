//! The `health_cases` table: Health's broken references, one row per record pointed at (and
//! per app, for a type not shared with it). The database keeps the rows as records, terms,
//! people and sharing change (`schema.sql`); nothing here writes them.

const std = @import("std");
const db = @import("../lib/db.zig");

pub const Case = struct {
    target: []const u8,
    app: []const u8,
    reason: []const u8,
    holders: i64,
    kept: bool,
};

pub const Counts = struct {
    open: u32,
    kept: u32,
};

pub const Holder = struct {
    id: []const u8,
    type_id: []const u8,
};

/// How many cases are open and how many are kept: two rows read, however many there are.
pub fn counts(connection: *db.Db) db.Error!Counts {
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare("SELECT n FROM health_totals WHERE kept = ?1");
    defer select.finalize();

    var found: [2]u32 = @splat(0);

    for (&found, 0..) |*n, kept| {
        try select.bind_int(1, @intCast(kept));

        if (try select.step()) {
            n.* = @intCast(select.read_int());
        }

        select.reset();
    }

    return .{
        .open = found[0],
        .kept = found[1],
    };
}

/// Where a list starts: after this target.
pub const After = struct {
    target: []const u8 = "",
};

/// The cases after a target, in the order of their target and app, at most `limit`; the
/// kept ones only when `kept`.
pub fn list(
    connection: *db.Db,
    arena: std.mem.Allocator,
    after: After,
    kept: bool,
    limit: u32,
) db.Error![]Case {
    std.debug.assert(limit > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    const columns = "SELECT target, app, reason, holders, kept FROM health_cases WHERE ";
    const rest = "target > ?1 ORDER BY target, app LIMIT ?2";
    var select = if (kept)
        try connection.prepare(columns ++ rest)
    else
        try connection.prepare(columns ++ "kept = 0 AND " ++ rest);
    defer select.finalize();

    try select.bind_text(1, after.target);
    try select.bind_int(2, limit);

    var found: std.ArrayList(Case) = .empty;

    while (try select.step()) {
        std.debug.assert(found.items.len < limit);

        found.append(arena, try select.read(Case, arena)) catch return error.OutOfMemory;
    }

    return found.items;
}

/// The cases of the same target after `case`: one per app, so only a few.
pub fn rest_of(
    connection: *db.Db,
    arena: std.mem.Allocator,
    case: Case,
    kept: bool,
) db.Error![]Case {
    std.debug.assert(case.target.len > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare(
        "SELECT target, app, reason, holders, kept FROM health_cases " ++
            "WHERE target = ?1 AND app > ?2 AND (?3 OR kept = 0) ORDER BY app",
    );
    defer select.finalize();

    try select.bind_text(1, case.target);
    try select.bind_text(2, case.app);
    try select.bind_int(3, @intFromBool(kept));

    var found: std.ArrayList(Case) = .empty;

    while (try select.step()) {
        found.append(arena, try select.read(Case, arena)) catch return error.OutOfMemory;
    }

    return found.items;
}

/// The case at `target` for `app`; null when there is none.
pub fn find(
    connection: *db.Db,
    arena: std.mem.Allocator,
    target: []const u8,
    app: []const u8,
) db.Error!?Case {
    // A caller's text: no row is about an empty target.
    if (target.len == 0) {
        return null;
    }

    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare(
        "SELECT target, app, reason, holders, kept FROM health_cases " ++
            "WHERE target = ?1 AND app = ?2",
    );
    defer select.finalize();

    try select.bind_text(1, target);
    try select.bind_text(2, app);

    if (!try select.step()) {
        return null;
    }

    return try select.read(Case, arena);
}

/// The records of a case, each once, by id: the next `limit` after the record `after`.
pub fn holders(
    connection: *db.Db,
    arena: std.mem.Allocator,
    case: Case,
    after: []const u8,
    limit: u32,
) db.Error![]Holder {
    std.debug.assert(case.target.len > 0);
    std.debug.assert(limit > 0);

    var select = try connection.prepare(
        "SELECT DISTINCT v.record, v.type_id FROM record_values v " ++
            "CROSS JOIN records h ON h.id = v.record " ++
            "WHERE v.value = ?1 AND v.kind = 'ref' AND v.slot IN ('live', 'pending') " ++
            "AND v.record > ?2 AND h.status <> 'trashed' " ++
            "AND (?3 <> 'not_shared' OR v.type_id IN (SELECT holder FROM type_unshared " ++
            "WHERE target = (SELECT type_id FROM records WHERE id = ?1) AND app = ?4)) " ++
            "ORDER BY v.record LIMIT ?5",
    );
    defer select.finalize();

    try select.bind_text(1, case.target);
    try select.bind_text(2, after);
    try select.bind_text(3, case.reason);
    try select.bind_text(4, case.app);
    try select.bind_int(5, limit);

    var found: std.ArrayList(Holder) = .empty;

    while (try select.step()) {
        std.debug.assert(found.items.len < limit);

        found.append(arena, try select.read(Holder, arena)) catch return error.OutOfMemory;
    }

    return found.items;
}

/// Every case worked out from the references themselves, in one reading: what the kept rows
/// must always equal. `unshared` as `"<holder type> <target type> <holder's app>"`.
const counted_whole =
    \\SELECT count(*) FROM (
    \\    SELECT target, app, reason, holders, kept FROM health_cases
    \\    EXCEPT SELECT * FROM whole
    \\) UNION ALL SELECT count(*) FROM (
    \\    SELECT * FROM whole
    \\    EXCEPT SELECT target, app, reason, holders, kept FROM health_cases
    \\) UNION ALL SELECT abs(n - (SELECT count(*) FROM health_cases c WHERE c.kept = t.kept))
    \\    FROM health_totals t
;

fn expect_whole(connection: *db.Db, arena: std.mem.Allocator) !void {
    std.debug.assert(connection.transaction_depth == 0);

    const content_type = @import("../model/content_type.zig");
    const briefs = try @import("content_types.zig").list_briefs(connection, arena);
    var unshared: std.ArrayList([]const u8) = .empty;

    for (briefs) |holder| {
        for (briefs) |target| {
            const shared = content_type.shared_of(.{
                .handle = target.handle,
                .name = target.name,
                .app = target.app,
                .shared = target.shared,
                .fields = &.{},
            });
            const open = if (holder.app.len == 0)
                target.app.len == 0
            else
                content_type.reaches(target.app, shared, holder.app);

            if (target.kind != .media and !open) {
                try unshared.append(arena, try std.fmt.allocPrint(arena, "{s} {s} {s}", .{
                    holder.id, target.id, holder.app,
                }));
            }
        }
    }

    var select = try connection.prepare(
        "WITH pairs AS (SELECT substr(value, 1, 2) AS h, substr(value, 4, 2) AS t, " ++
            "substr(value, 7) AS app FROM carray(?1)), " ++
            "links AS (SELECT DISTINCT v.value AS target, v.record AS holder, " ++
            "CASE WHEN r.status <> 'trashed' THEN pairs.app ELSE '' END AS app, " ++
            "CASE WHEN r.id IS NULL AND m.id IS NULL THEN 'gone' " ++
            "WHEN coalesce(r.status, m.status) = 'trashed' THEN 'deleted' " ++
            "ELSE 'not_shared' END AS reason FROM record_values v " ++
            "JOIN records h ON h.id = v.record AND h.status <> 'trashed' " ++
            "LEFT JOIN records r ON r.id = v.value LEFT JOIN terms m ON m.id = v.value " ++
            "LEFT JOIN pairs ON pairs.h = v.type_id AND pairs.t = r.type_id " ++
            "WHERE v.kind = 'ref' AND v.slot IN ('live', 'pending') " ++
            "AND v.value NOT IN (SELECT id FROM users) " ++
            "AND (m.id IS NULL OR m.status = 'trashed') " ++
            "AND (r.id IS NULL OR r.status = 'trashed' OR pairs.h IS NOT NULL)), " ++
            "found AS (SELECT target, app, min(reason) AS reason, count(*) AS holders " ++
            "FROM links GROUP BY target, app), " ++
            "whole AS (SELECT f.*, k.target IS NOT NULL FROM found f LEFT JOIN health_kept k " ++
            "ON k.target = f.target AND k.app = f.app AND k.reason = f.reason " ++
            "AND k.holders = f.holders) " ++ counted_whole,
    );
    defer select.finalize();

    try select.bind_texts(1, unshared.items);

    while (try select.step()) {
        try std.testing.expectEqual(0, select.read_int());
    }
}

/// The other numbers kept of records, counted again: each must be the same.
fn expect_counts(connection: *db.Db) !void {
    std.debug.assert(connection.transaction_depth == 0);

    const pairs = [_][2][]const u8{
        .{
            "SELECT type_id, status, n FROM record_statuses WHERE n <> 0",
            "SELECT type_id, status, COUNT(*) FROM records GROUP BY type_id, status",
        },
        .{
            "SELECT type_id, who, n FROM access_by_type",
            "SELECT r.type_id, a.who, COUNT(*) FROM access a JOIN records r ON r.id = a.target " ++
                "GROUP BY r.type_id, a.who",
        },
        .{
            "SELECT type_id, field, status, record FROM record_empties",
            "SELECT r.type_id, c.field, r.status, r.id FROM records r " ++
                "JOIN record_counts c ON c.type_id = r.type_id WHERE c.field <> '' " ++
                "AND NOT EXISTS (SELECT 1 FROM record_values v WHERE v.record = r.id " ++
                "AND v.type_id = r.type_id AND v.slot = 'live' AND v.field = c.field " ++
                "AND v.ordinal = 0 AND v.kind NOT IN ('ref', 'long'))",
        },
    };

    inline for (pairs) |pair| {
        var select = try connection.prepare(
            "SELECT (SELECT COUNT(*) FROM (SELECT * FROM (" ++ pair[0] ++ ") EXCEPT SELECT * " ++
                "FROM (" ++ pair[1] ++ "))) + (SELECT COUNT(*) FROM (SELECT * FROM (" ++ pair[1] ++
                ") EXCEPT SELECT * FROM (" ++ pair[0] ++ ")))",
        );
        defer select.finalize();

        try std.testing.expect(try select.step());
        try std.testing.expectEqual(0, select.read_int());
    }
}

test "the kept cases equal a full reading after every change, whatever the change" {
    var fixture: db.testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const connection = &fixture.connection;

    try connection.exec(
        \\INSERT INTO taxonomies (id, handle, name, icon, public, system, editor, editor_config,
        \\    definition, created_at, updated_at)
        \\    VALUES ('x0', 'topic', 'Topic', '', 1, 0, '', '', '{}', 1, 1);
    );

    // Types t0 to t3, records r0 to r9, terms m0 and m1, people u0 and u1: `%` is one of
    // them, `#` a sharing rule, `&` a place a value is kept, `@` a thing to point at.
    const changes = [_][]const u8{
        "INSERT OR IGNORE INTO content_types (id, handle, name, icon, public, system, " ++
            "editor, editor_config, definition, created_at, updated_at) " ++
            "VALUES ('t%', 'type%', 'Type', '', 1, 0, '', '', '#', 1, 1)",
        "UPDATE content_types SET definition = '#' WHERE id = 't%'",
        "DELETE FROM content_types WHERE id = 't%'",
        "INSERT OR IGNORE INTO records (id, type_id, status, changed, version, created_at, " ++
            "updated_at) SELECT 'r*', id, 'draft', 0, 1, 1, 1 FROM content_types " ++
            "WHERE id = 't%'",
        "INSERT OR IGNORE INTO records (id, type_id, status, changed, version, created_at, " ++
            "updated_at) SELECT 'r*', id, 'trashed', 0, 1, 1, 1 FROM content_types " ++
            "WHERE id = 't%'",
        "UPDATE records SET status = 'trashed' WHERE id = 'r*'",
        "UPDATE records SET status = 'published' WHERE id = 'r*'",
        "DELETE FROM records WHERE id = 'r*'",
        "INSERT OR IGNORE INTO record_values (record, slot, type_id, field, ordinal, kind, " ++
            "value) SELECT id, &, 'ref', '@' FROM records WHERE id = 'r*'",
        "DELETE FROM record_values WHERE record = 'r*' AND slot = 'live'",
        "DELETE FROM record_values WHERE kind = 'ref' AND value = '@'",
        "UPDATE record_values SET value = '@' WHERE record = 'r*' AND ordinal = 0",
        "DELETE FROM record_values WHERE record = 'r*' AND slot = 'live'; " ++
            "UPDATE record_values SET slot = 'live' WHERE record = 'r*' AND slot = 'pending'",
        "UPDATE OR IGNORE record_values SET slot = 'aside' WHERE record = 'r*'",
        "UPDATE OR IGNORE record_values SET slot = 'pending' WHERE record = 'r*'",
        "INSERT OR IGNORE INTO terms (id, type_id, status, changed, version, created_at, " ++
            "updated_at) VALUES ('m%', 'x0', 'draft', 0, 1, 1, 1)",
        "UPDATE terms SET status = 'trashed' WHERE id = 'm%'",
        "UPDATE terms SET status = 'published' WHERE id = 'm%'",
        "DELETE FROM terms WHERE id = 'm%'",
        "INSERT OR IGNORE INTO users (id, email, display_name, created_at, updated_at) " ++
            "VALUES ('u%', 'u%', 'U', 1, 1)",
        "DELETE FROM users WHERE id = 'u%'",
        "INSERT INTO health_kept SELECT target, app, reason, holders, 1 FROM health_cases " ++
            "WHERE target = '@' ON CONFLICT (target, app) DO UPDATE SET " ++
            "reason = excluded.reason, holders = excluded.holders",
        "DELETE FROM health_kept WHERE target = '@'",
        "INSERT OR IGNORE INTO access (id, target, who, status, created_at, updated_at) " ++
            "SELECT 'a*' || id, id, 'who%', 'active', 1, 1 FROM records WHERE id = 'r*'",
        "UPDATE OR IGNORE access SET who = 'who%' WHERE target = 'r*'",
        "DELETE FROM access WHERE target = 'r*'",
        "UPDATE records SET type_id = 't%' WHERE id = 'r*' " ++
            "AND EXISTS (SELECT 1 FROM content_types WHERE id = 't%')",
        "INSERT OR IGNORE INTO record_values (record, slot, type_id, field, ordinal, kind, " ++
            "value) SELECT id, &, 'text', 'h' FROM records WHERE id = 'r*'",
        "UPDATE OR IGNORE record_values SET field = 'h' WHERE record = 'r*' AND kind = 'text'",
        "DELETE FROM record_values WHERE record = 'r*' AND kind = 'text'",
    };
    const rules = [_][]const u8{
        "{\"kind\":\"record\"}",
        "{\"kind\":\"record\",\"app\":\"shop\"}",
        "{\"kind\":\"record\",\"app\":\"www\",\"shared\":null}",
        "{\"kind\":\"record\",\"app\":\"www\",\"shared\":{\"all\":true,\"apps\":[]}}",
        "{\"kind\":\"record\",\"app\":\"www\",\"shared\":{\"all\":false,\"apps\":[\"shop\"]}}",
        "{\"kind\":\"record\",\"app\":\"\",\"shared\":{\"all\":false,\"apps\":[\"shop\"]}}",
        "{\"kind\":\"media\",\"app\":\"shop\"}",
    };
    const places = [_][]const u8{
        "'live', type_id, 'f', 0",
        "'live', type_id, 'g', 1",
        "'pending', type_id, 'f', 0",
        "'pending', type_id, 'g', 0",
        "'aside', type_id, 'f', 0",
    };
    var prng = std.Random.DefaultPrng.init(0x4ea17);
    const random = prng.random();
    var cases_seen: u32 = 0;
    var kept_seen: u32 = 0;

    for (0..6_000) |step| {
        _ = arena_state.reset(.retain_capacity);

        const arena = arena_state.allocator();
        // Values and links most often, so there is something to break.
        const pick = random.uintLessThan(usize, changes.len + 8);
        const change = changes[if (pick < changes.len) pick else 8 - @as(usize, pick % 2) * 5];
        const target = switch (random.uintLessThan(u32, 8)) {
            0 => try std.fmt.allocPrint(arena, "m{d}", .{random.uintLessThan(u32, 2)}),
            1 => try std.fmt.allocPrint(arena, "u{d}", .{random.uintLessThan(u32, 2)}),
            else => try std.fmt.allocPrint(arena, "r{d}", .{random.uintLessThan(u32, 10)}),
        };
        const own: u8 = if (std.mem.indexOf(u8, change, "'t%'") != null) 4 else 2;
        var sql: std.ArrayList(u8) = .empty;
        const number = '0' + random.uintLessThan(u8, own);
        const record = '0' + random.uintLessThan(u8, 10);

        for (change) |byte| {
            switch (byte) {
                '%' => try sql.append(arena, number),
                '*' => try sql.append(arena, record),
                '@' => try sql.appendSlice(arena, target),
                '#' => try sql.appendSlice(arena, rules[random.uintLessThan(usize, rules.len)]),
                '&' => {
                    const place = places[random.uintLessThan(usize, places.len)];
                    try sql.appendSlice(arena, place);
                },
                else => try sql.append(arena, byte),
            }
        }

        var parts = std.mem.splitSequence(u8, sql.items, "; ");

        while (parts.next()) |part| {
            var statement = try connection.prepare_dynamic(part);
            defer statement.finalize();

            try statement.exec();
        }

        expect_counts(connection) catch |err| {
            std.debug.print("step {d}: {s}\n", .{ step, sql.items });
            return err;
        };
        expect_whole(connection, arena) catch |err| {
            std.debug.print("step {d}: {s}\n", .{ step, sql.items });
            return err;
        };

        const counted = try counts(connection);

        cases_seen += counted.open;
        kept_seen += counted.kept;
    }

    try std.testing.expect(cases_seen > 1_000);
    try std.testing.expect(kept_seen > 100);
}
