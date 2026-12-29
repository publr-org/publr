//! `activity`: one row per top-level write that completed, appended in its transaction and
//! never changed or removed (triggers refuse it). Not indexed beyond its id, which is the
//! order things happened; a list scans back from the newest.

const std = @import("std");
const db = @import("../lib/db.zig");

pub const list_max: u32 = 200;

pub const Row = struct {
    id: i64,
    at: i64,
    actor: []const u8,
    app: []const u8,
    operation: []const u8,
    input: []const u8,
    /// A JSON array of unit names: `record:<id>`, `plugin:<name>`.
    units: []const u8,
    /// A JSON array of the operations it set off inside.
    calls: []const u8,
};

/// What a list keeps: each set filter must hold, `before` pages back.
pub const Filter = struct {
    actor: ?[]const u8 = null,
    operation: ?[]const u8 = null,
    /// A unit the entry changed, exactly: `plugin:greeter`.
    unit: ?[]const u8 = null,
    since: ?i64 = null,
    until: ?i64 = null,
    before: ?i64 = null,
};

/// One entry of `changes`: what it takes to say it, never the whole input (a file's text).
pub const Change = struct {
    at: i64,
    actor: []const u8,
    operation: []const u8,
    /// The first unit it changed, `record:<id>`; empty when none.
    unit: []const u8,
    /// `path` (or a merge's `branch`) and `transition` from its input, empty when it has none.
    path: []const u8,
    transition: []const u8,
};

/// How far back `changes` looks, in entries: a long run of anything else ends the list.
pub const changes_window: u32 = 2000;

/// The newest entries of the `operations` (a JSON array of names) made by someone signed in or
/// running the site, since the site was made: its own setting up is not a change to it.
pub fn changes(
    connection: *db.Db,
    arena: std.mem.Allocator,
    operations: []const []const u8,
    limit: u32,
) db.Error![]const Change {
    std.debug.assert(limit > 0 and limit <= list_max);
    std.debug.assert(operations.len > 0);

    var select = try connection.prepare("WITH newest(id) AS " ++
        "(SELECT coalesce(max(id), 0) - ?3 FROM activity) " ++
        "SELECT at, actor, operation, coalesce(json_extract(units, '$[0]'), ''), " ++
        "CASE WHEN json_valid(input) THEN coalesce(json_extract(input, '$.path'), " ++
        "json_extract(input, '$.branch'), '') " ++
        "ELSE '' END, " ++
        "CASE WHEN json_valid(input) THEN coalesce(json_extract(input, '$.transition'), '') " ++
        "ELSE '' END " ++
        "FROM activity WHERE id > (SELECT id FROM newest) AND id > coalesce((SELECT max(id) " ++
        "FROM activity WHERE operation = 'project.init' AND id > (SELECT id FROM newest)), 0) " ++
        "AND operation IN carray(?1) AND actor != 'anonymous' " ++
        "AND actor NOT LIKE 'visitor:%' ORDER BY id DESC LIMIT ?2");
    defer select.finalize();

    try select.bind_texts(1, operations);
    try select.bind_int(2, limit);
    try select.bind_int(3, changes_window);

    var rows: std.ArrayList(Change) = .empty;

    while (try select.step()) {
        std.debug.assert(rows.items.len < limit);
        rows.append(arena, try select.read(Change, arena)) catch return error.OutOfMemory;
    }

    return rows.items;
}

/// The newest entry's id, 0 for an empty log: it moves with every write, so a copy that took
/// it knows whether the site changed since.
pub fn latest(connection: *db.Db) db.Error!i64 {
    std.debug.assert(list_max > 0);

    var select = try connection.prepare("SELECT coalesce(max(id), 0) FROM activity");
    defer select.finalize();

    const found = try select.step();

    std.debug.assert(found);

    const id = select.read_int();

    std.debug.assert(id >= 0);

    return id;
}

/// The newest write to the site itself, 0 for none: what only concerns the people working on
/// it (their accounts, devices, sign-ins, pins, views, AI conversations) and the site setting
/// itself up are left out. `until_ms`: only what was made by then.
pub fn latest_site_write(connection: *db.Db, until_ms: ?i64) db.Error!i64 {
    std.debug.assert(list_max > 0);
    std.debug.assert(until_ms == null or until_ms.? >= 0);

    var select = try connection.prepare("SELECT coalesce(max(id), 0) FROM activity WHERE " ++
        "operation NOT LIKE 'user.%' AND operation NOT LIKE 'device.%' AND " ++
        "operation NOT LIKE 'sign\\_on.%' ESCAPE '\\' AND operation NOT LIKE 'identity.%' AND " ++
        "operation NOT LIKE 'rail.%' AND operation NOT LIKE 'view%' AND " ++
        "operation NOT LIKE 'ai.%' AND operation NOT LIKE 'health.%' AND " ++
        "operation NOT LIKE 'job.%' AND operation != 'project.init' AND " ++
        "(?1 IS NULL OR at <= ?1)");
    defer select.finalize();

    try bind_optional_int(&select, 1, until_ms);

    const found = try select.step();

    std.debug.assert(found);

    const id = select.read_int();

    std.debug.assert(id >= 0);

    return id;
}

pub fn append(connection: *db.Db, row: Row) db.Error!void {
    std.debug.assert(row.operation.len > 0);
    std.debug.assert(row.at >= 0);

    var insert = try connection.prepare("INSERT INTO activity " ++
        "(at, actor, app, operation, input, units, calls) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)");
    defer insert.finalize();

    try insert.bind_int(1, row.at);
    try insert.bind_text(2, row.actor);
    try insert.bind_text(3, row.app);
    try insert.bind_text(4, row.operation);
    try insert.bind_text(5, row.input);
    try insert.bind_text(6, row.units);
    try insert.bind_text(7, row.calls);
    try insert.exec();
}

/// The most of entries' inputs, units and calls one page reads: a page of bulk calls (each
/// input up to its kept 64 KiB) ends sooner, and the next page goes on from it.
pub const page_bytes_max: u32 = 2 << 20;

/// A page of entries, newest first. `more`: it ended at its limit or at `page_bytes_max`,
/// so older ones may follow.
pub fn PageOf(comptime Entry: type) type {
    return struct {
        rows: []const Entry,
        more: bool,
    };
}

pub const Page = PageOf(Row);

pub fn list(
    connection: *db.Db,
    arena: std.mem.Allocator,
    filter: Filter,
    limit: u32,
) db.Error!Page {
    std.debug.assert(limit > 0 and limit <= list_max);
    std.debug.assert(page_bytes_max > list_max);

    var select = try connection.prepare("SELECT id, at, actor, app, operation, input, units, " ++
        "calls FROM activity WHERE (?1 IS NULL OR actor = ?1) AND (?2 IS NULL OR " ++
        "operation = ?2) AND (?3 IS NULL OR id IN (SELECT activity FROM activity_units " ++
        "WHERE unit = ?3)) AND (?4 IS NULL OR at >= ?4) AND (?5 IS NULL OR at < ?5) " ++
        "AND (?6 IS NULL OR id < ?6) ORDER BY id DESC LIMIT ?7");
    defer select.finalize();

    try select.bind_optional_text(1, filter.actor);
    try select.bind_optional_text(2, filter.operation);
    try select.bind_optional_text(3, filter.unit);
    try bind_optional_int(&select, 4, filter.since);
    try bind_optional_int(&select, 5, filter.until);
    try bind_optional_int(&select, 6, filter.before);
    try select.bind_int(7, limit);

    var rows: std.ArrayList(Row) = .empty;
    var bytes: u64 = 0;

    while (bytes < page_bytes_max and try select.step()) {
        std.debug.assert(rows.items.len < limit);

        const row = try select.read(Row, arena);

        bytes += row.input.len + row.units.len + row.calls.len;
        rows.append(arena, row) catch return error.OutOfMemory;
    }

    return .{
        .rows = rows.items,
        .more = rows.items.len == limit or bytes >= page_bytes_max,
    };
}

pub fn bind_optional_int(statement: anytype, index: u31, value: ?i64) db.Error!void {
    std.debug.assert(index > 0);

    if (value) |number| {
        try statement.bind_int(index, number);
    } else {
        try statement.bind_null(index);
    }
}

test "the logs: appended, never updated or deleted" {
    var fixture: db.testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const connection = &fixture.connection;

    try append(connection, .{
        .id = 0,
        .at = 1,
        .actor = "system",
        .app = "",
        .operation = "record.save",
        .input = "{}",
        .units = "[]",
        .calls = "[]",
    });

    try @import("errors.zig").append(connection, .{
        .id = 0,
        .at = 2,
        .actor = "system",
        .app = "",
        .operation = "record.save",
        .input = "{}",
        .calls = "[]",
        .@"error" = "Invalid",
        .message = "",
        .failed_in = "",
    });

    const statements = [_][:0]const u8{
        "UPDATE activity SET actor = 'x'",
        "DELETE FROM activity",
        "DELETE FROM errors",
    };

    inline for (statements) |sql| {
        const refused = if (connection.exec(sql)) |_| false else |_| true;

        try std.testing.expect(refused);
    }
}
