//! One-time sign-in codes core made for a provider: by hash, single use, until they expire.

const std = @import("std");
const db = @import("../lib/db.zig");

pub const hash_len: u32 = 32;
pub const cleanup_batch: u32 = 256;

pub const Code = struct {
    provider: []const u8,
    value: []const u8,
    asked: bool,
    expires_at: i64,
};

pub fn put(connection: *db.Db, code_hash: *const [hash_len]u8, code: Code) db.Error!void {
    std.debug.assert(code.provider.len > 0);
    std.debug.assert(code.expires_at > 0);

    var statement = try connection.prepare(
        "INSERT INTO sign_in_codes (code_hash, provider, value, asked, expires_at) " ++
            "VALUES (?1, ?2, ?3, ?4, ?5)",
    );
    defer statement.finalize();

    try statement.bind_blob(1, code_hash);
    try statement.bind_text(2, code.provider);
    try statement.bind_text(3, code.value);
    try statement.bind_int(4, @intFromBool(code.asked));
    try statement.bind_int(5, code.expires_at);
    try statement.exec();
}

/// The code, when it is there and not expired; it is not used up.
pub fn find(
    connection: *db.Db,
    arena: std.mem.Allocator,
    code_hash: *const [hash_len]u8,
    now_ms: i64,
) db.Error!?Code {
    std.debug.assert(now_ms >= 0);
    std.debug.assert(code_hash.len == hash_len);

    var statement = try connection.prepare(
        "SELECT provider, value, asked, expires_at FROM sign_in_codes " ++
            "WHERE code_hash = ?1 AND expires_at > ?2",
    );
    defer statement.finalize();

    try statement.bind_blob(1, code_hash);
    try statement.bind_int(2, now_ms);

    if (!try statement.step()) {
        return null;
    }

    const Columns = struct {
        provider: []const u8,
        value: []const u8,
        asked: i64,
        expires_at: i64,
    };
    const columns = try statement.read(Columns, arena);

    return .{
        .provider = columns.provider,
        .value = columns.value,
        .asked = columns.asked != 0,
        .expires_at = columns.expires_at,
    };
}

/// Uses the code up. False when it was already gone: used, or never made.
pub fn take(connection: *db.Db, code_hash: *const [hash_len]u8) db.Error!bool {
    std.debug.assert(code_hash.len == hash_len);
    std.debug.assert(cleanup_batch > 0);

    var statement = try connection.prepare("DELETE FROM sign_in_codes WHERE code_hash = ?1");
    defer statement.finalize();

    try statement.bind_blob(1, code_hash);
    try statement.exec();

    return connection.changes() == 1;
}

/// Forgets codes past their expiry.
pub fn cleanup(connection: *db.Db, now_ms: i64) db.Error!u32 {
    std.debug.assert(now_ms >= 0);
    std.debug.assert(cleanup_batch > 0);

    var statement = try connection.prepare(
        "DELETE FROM sign_in_codes WHERE rowid IN " ++
            "(SELECT rowid FROM sign_in_codes WHERE expires_at <= ?1 LIMIT " ++
            std.fmt.comptimePrint("{d}", .{cleanup_batch}) ++ ")",
    );
    defer statement.finalize();

    try statement.bind_int(1, now_ms);
    try statement.exec();

    return connection.changes();
}

test "a code is found until it expires and taken once" {
    var fixture: db.testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const hash: [hash_len]u8 = @splat(7);
    const other: [hash_len]u8 = @splat(8);

    try put(&fixture.connection, &hash, .{
        .provider = "magic_link",
        .value = "ann@example.com",
        .asked = true,
        .expires_at = 2_000,
    });

    const found = (try find(&fixture.connection, arena, &hash, 1_000)).?;
    try std.testing.expectEqualStrings("ann@example.com", found.value);
    try std.testing.expect(found.asked);
    try std.testing.expect(try find(&fixture.connection, arena, &hash, 2_000) == null);
    try std.testing.expect(try find(&fixture.connection, arena, &other, 1_000) == null);
    try std.testing.expect(try take(&fixture.connection, &hash));
    try std.testing.expect(!try take(&fixture.connection, &hash));
    try std.testing.expectEqual(@as(u32, 0), try cleanup(&fixture.connection, 3_000));
}
