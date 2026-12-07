const std = @import("std");
const db = @import("../lib/db.zig");
const connections = @import("../model/connections.zig");

/// One row of `connections`, its tokens still sealed. Field order is the column order of
/// `select_connection`.
pub const Row = struct {
    plugin: []const u8,
    name: []const u8,
    status: []const u8,
    message: []const u8,
    access: db.Blob,
    refresh: db.Blob,
    expires_at: i64,
    pending: db.Blob,
    connected_by: []const u8,
    updated_at: i64,
    relay: []const u8,
};

const select_connection = "SELECT plugin, name, status, message, access, refresh, " ++
    "expires_at, pending, connected_by, updated_at, relay FROM connections";

pub fn get(
    connection: *db.Db,
    arena: std.mem.Allocator,
    plugin: []const u8,
    name: []const u8,
) db.Error!?Row {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(connections.valid_name(name));

    var select = try connection.prepare(select_connection ++ " WHERE plugin = ?1 AND name = ?2");
    defer select.finalize();

    try select.bind_text(1, plugin);
    try select.bind_text(2, name);

    if (!try select.step()) {
        return null;
    }

    return try select.read(Row, arena);
}

/// The code came back: the row waits for the swap, its tokens kept until it succeeds.
pub fn begin(
    connection: *db.Db,
    plugin: []const u8,
    name: []const u8,
    pending: []const u8,
    by: []const u8,
    now_ms: i64,
) db.Error!void {
    std.debug.assert(connections.valid_name(name));
    std.debug.assert(pending.len > 0);

    var statement = try connection.prepare(
        "INSERT INTO connections (plugin, name, status, pending, connected_by, updated_at) " ++
            "VALUES (?1, ?2, 'connecting', ?3, ?4, ?5) ON CONFLICT(plugin, name) DO UPDATE " ++
            "SET status = 'connecting', message = '', pending = ?3, connected_by = ?4, " ++
            "updated_at = ?5",
    );
    defer statement.finalize();

    try statement.bind_text(1, plugin);
    try statement.bind_text(2, name);
    try statement.bind_blob(3, pending);
    try statement.bind_text(4, by);
    try statement.bind_int(5, now_ms);
    try statement.exec();
}

/// What a token answer leaves: the sealed tokens, connected. An empty `refresh` keeps the
/// one held (a refresh answer often carries none).
pub const Tokens = struct {
    access: []const u8,
    refresh: []const u8,
    expires_at: i64,
    /// The relay the tokens came through, refreshed through again; empty for the owner's
    /// own app.
    relay: []const u8 = "",
};

pub fn connected(
    connection: *db.Db,
    plugin: []const u8,
    name: []const u8,
    tokens: Tokens,
    now_ms: i64,
) db.Error!void {
    std.debug.assert(connections.valid_name(name));
    std.debug.assert(tokens.access.len > 0);

    var statement = try connection.prepare(
        "UPDATE connections SET status = 'connected', message = '', access = ?3, " ++
            "refresh = CASE WHEN length(?4) > 0 THEN ?4 ELSE refresh END, expires_at = ?5, " ++
            "pending = x'', updated_at = ?6, relay = ?7 WHERE plugin = ?1 AND name = ?2",
    );
    defer statement.finalize();

    try statement.bind_text(1, plugin);
    try statement.bind_text(2, name);
    try statement.bind_blob(3, tokens.access);
    try statement.bind_blob(4, tokens.refresh);
    try statement.bind_int(5, tokens.expires_at);
    try statement.bind_int(6, now_ms);
    try statement.bind_text(7, tokens.relay);
    try statement.exec();
}

/// The swap or a refresh was refused: the tokens go, the reason stays.
pub fn failed(
    connection: *db.Db,
    plugin: []const u8,
    name: []const u8,
    message: []const u8,
    now_ms: i64,
) db.Error!void {
    std.debug.assert(connections.valid_name(name));
    std.debug.assert(message.len > 0);

    var statement = try connection.prepare(
        "UPDATE connections SET status = 'failed', message = ?3, access = x'', " ++
            "refresh = x'', expires_at = 0, pending = x'', updated_at = ?4 " ++
            "WHERE plugin = ?1 AND name = ?2",
    );
    defer statement.finalize();

    try statement.bind_text(1, plugin);
    try statement.bind_text(2, name);
    try statement.bind_text(3, message[0..@min(message.len, connections.message_len_max)]);
    try statement.bind_int(4, now_ms);
    try statement.exec();
}

/// A token of the connection sealed again under another key, the rest as it is.
pub const Part = enum { access, refresh };

pub fn resealed(
    connection: *db.Db,
    plugin: []const u8,
    name: []const u8,
    comptime part: Part,
    sealed: []const u8,
) db.Error!void {
    std.debug.assert(connections.valid_name(name));
    std.debug.assert(sealed.len > 0);

    var statement = try connection.prepare(switch (part) {
        .access => "UPDATE connections SET access = ?3 WHERE plugin = ?1 AND name = ?2",
        .refresh => "UPDATE connections SET refresh = ?3 WHERE plugin = ?1 AND name = ?2",
    });
    defer statement.finalize();

    try statement.bind_text(1, plugin);
    try statement.bind_text(2, name);
    try statement.bind_blob(3, sealed);
    try statement.exec();
}

/// Disconnects: the row and its tokens go. False when there was none.
pub fn delete(connection: *db.Db, plugin: []const u8, name: []const u8) db.Error!bool {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(connections.valid_name(name));

    var statement = try connection.prepare(
        "DELETE FROM connections WHERE plugin = ?1 AND name = ?2",
    );
    defer statement.finalize();

    try statement.bind_text(1, plugin);
    try statement.bind_text(2, name);
    try statement.exec();

    return connection.changes() == 1;
}

test "a connection waits, connects, keeps its refresh token, fails and goes" {
    var fixture: db.testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const connection = &fixture.connection;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expect(try get(connection, arena, "booking", "google") == null);

    try begin(connection, "booking", "google", "sealed-code", "u_ada", 10);
    const waiting = (try get(connection, arena, "booking", "google")).?;

    try std.testing.expectEqualStrings("connecting", waiting.status);

    try connected(connection, "booking", "google", .{
        .access = "a1",
        .refresh = "r1",
        .expires_at = 99,
    }, 20);
    try connected(connection, "booking", "google", .{
        .access = "a2",
        .refresh = "",
        .expires_at = 199,
    }, 30);

    const row = (try get(connection, arena, "booking", "google")).?;

    try std.testing.expectEqualStrings("connected", row.status);
    try std.testing.expectEqualStrings("a2", row.access.bytes);
    try std.testing.expectEqualStrings("r1", row.refresh.bytes);
    try std.testing.expectEqual(@as(usize, 0), row.pending.bytes.len);

    try failed(connection, "booking", "google", "invalid_grant", 40);

    const refused = (try get(connection, arena, "booking", "google")).?;

    try std.testing.expectEqualStrings("invalid_grant", refused.message);
    try std.testing.expectEqual(@as(usize, 0), refused.access.bytes.len);
    try std.testing.expect(try delete(connection, "booking", "google"));
    try std.testing.expect(!try delete(connection, "booking", "google"));
}
