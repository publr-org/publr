//! The `outside_waits` table: pages the server drew for a request while an outside call made
//! them wait, one row per page, plugin and operation, for Site Health.

const std = @import("std");
const db = @import("../lib/db.zig");

/// The most cases Site Health lists at once.
pub const listed_max: u32 = 200;

/// Which page waited on which plugin's call.
pub const Key = struct {
    app: []const u8,
    page: []const u8,
    plugin: []const u8,
    /// The plugin's operation that called out; empty when none ran.
    operation: []const u8,
};

pub const Case = struct {
    app: []const u8,
    page: []const u8,
    plugin: []const u8,
    operation: []const u8,
    times: i64,
    longest_ms: i64,
    last_at: i64,
    kept_at: i64,
};

/// One more wait of `key`, `waited_ms` long. A case kept as it is stays kept.
pub fn note(connection: *db.Db, key: Key, waited_ms: i64, now_ms: i64) db.Error!void {
    std.debug.assert(key.page.len > 0);
    std.debug.assert(key.plugin.len > 0);
    std.debug.assert(waited_ms >= 0);

    var statement = try connection.prepare(
        "INSERT INTO outside_waits (app, page, plugin, operation, times, longest_ms, last_at) " ++
            "VALUES (?1, ?2, ?3, ?4, 1, ?5, ?6) " ++
            "ON CONFLICT (app, page, plugin, operation) DO UPDATE SET " ++
            "times = times + 1, longest_ms = max(longest_ms, excluded.longest_ms), " ++
            "last_at = excluded.last_at",
    );
    defer statement.finalize();

    try bind_key(&statement, key);
    try statement.bind_int(5, waited_ms);
    try statement.bind_int(6, now_ms);
    try statement.exec();
}

/// The cases seen since `since_ms` and the ones kept as they are, open ones first, the
/// latest first; at most `listed_max`.
pub fn list(connection: *db.Db, arena: std.mem.Allocator, since_ms: i64) db.Error![]const Case {
    std.debug.assert(since_ms >= 0);

    var select = try connection.prepare(
        "SELECT app, page, plugin, operation, times, longest_ms, last_at, kept_at " ++
            "FROM outside_waits WHERE last_at >= ?1 OR kept_at > 0 " ++
            "ORDER BY kept_at > 0, last_at DESC LIMIT ?2",
    );
    defer select.finalize();

    try select.bind_int(1, since_ms);
    try select.bind_int(2, listed_max);

    var cases: std.ArrayList(Case) = .empty;

    while (try select.step()) {
        try cases.append(arena, try select.read(Case, arena));
    }

    return cases.items;
}

/// How many cases seen since `since_ms` count as problems: not kept as they are. With
/// `page`, only that page's of `app`.
pub fn open(connection: *db.Db, since_ms: i64, app: []const u8, page: []const u8) db.Error!u32 {
    std.debug.assert(since_ms >= 0);
    std.debug.assert(page.len == 0 or app.len > 0);

    var select = try connection.prepare(
        "SELECT count(*) FROM outside_waits WHERE last_at >= ?1 AND kept_at = 0 " ++
            "AND (?3 = '' OR (app = ?2 AND page = ?3))",
    );
    defer select.finalize();

    try select.bind_int(1, since_ms);
    try select.bind_text(2, app);
    try select.bind_text(3, page);

    if (!try select.step()) {
        return 0;
    }

    return @intCast(select.read_int());
}

/// `key` kept as it is from `now_ms`, or counting again when `now_ms` is 0. False when no
/// such case was noted.
pub fn keep(connection: *db.Db, key: Key, now_ms: i64) db.Error!bool {
    std.debug.assert(now_ms >= 0);
    std.debug.assert(key.page.len > 0);

    var statement = try connection.prepare(
        "UPDATE outside_waits SET kept_at = ?5 " ++
            "WHERE app = ?1 AND page = ?2 AND plugin = ?3 AND operation = ?4",
    );
    defer statement.finalize();

    try bind_key(&statement, key);
    try statement.bind_int(5, now_ms);
    try statement.exec();

    return connection.changes() > 0;
}

fn bind_key(statement: *db.Statement, key: Key) db.Error!void {
    std.debug.assert(key.plugin.len > 0);

    try statement.bind_text(1, key.app);
    try statement.bind_text(2, key.page);
    try statement.bind_text(3, key.plugin);
    try statement.bind_text(4, key.operation);
}

test "a page's waits on one call are one case; keeping it takes it out of the count" {
    var fixture: db.testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const connection = &fixture.connection;
    const key: Key = .{
        .app = "www",
        .page = "content/account/deals.publr",
        .plugin = "crm",
        .operation = "crm.vip",
    };

    try note(connection, key, 300, 1_000);
    try note(connection, key, 120, 2_000);

    const cases = try list(connection, arena, 0);

    try std.testing.expectEqual(@as(usize, 1), cases.len);
    try std.testing.expectEqual(@as(i64, 2), cases[0].times);
    try std.testing.expectEqual(@as(i64, 300), cases[0].longest_ms);
    try std.testing.expectEqual(@as(i64, 2_000), cases[0].last_at);
    try std.testing.expectEqual(@as(u32, 1), try open(connection, 0, "", ""));
    try std.testing.expectEqual(@as(u32, 1), try open(connection, 0, "www", key.page));
    try std.testing.expectEqual(@as(u32, 0), try open(connection, 0, "www", "content/x.publr"));
    // Not seen since: closed by itself.
    try std.testing.expectEqual(@as(u32, 0), try open(connection, 5_000, "", ""));

    try std.testing.expect(try keep(connection, key, 3_000));
    try std.testing.expectEqual(@as(u32, 0), try open(connection, 0, "", ""));
    // Kept cases stay listed, however old.
    try std.testing.expectEqual(@as(usize, 1), (try list(connection, arena, 5_000)).len);

    try std.testing.expect(try keep(connection, key, 0));
    try std.testing.expectEqual(@as(u32, 1), try open(connection, 0, "", ""));
    try std.testing.expect(!try keep(connection, .{
        .app = "www",
        .page = "content/x.publr",
        .plugin = "crm",
        .operation = "",
    }, 1));
}
