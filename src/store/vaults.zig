//! The keys of the vaults Publr opens on the server, each sealed with the project's key.
const std = @import("std");
const db = @import("../lib/db.zig");
const vault = @import("../publr/model/vault.zig");
const secrets = @import("../model/secrets.zig");

/// A vault's key, still sealed; null when the vault has none yet.
pub fn sealed_key(
    connection: *db.Db,
    arena: std.mem.Allocator,
    name: []const u8,
) db.Error!?[]const u8 {
    std.debug.assert(vault.valid_name(name));
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare("SELECT sealed FROM vaults WHERE name = ?1");
    defer select.finalize();

    try select.bind_text(1, name);

    if (!try select.step()) {
        return null;
    }

    const Row = struct {
        sealed: db.Blob,
    };
    const row = try select.read(Row, arena);

    return row.sealed.bytes;
}

/// Keeps a new vault's sealed key; one already kept stays.
pub fn put(connection: *db.Db, name: []const u8, sealed: []const u8, now_ms: i64) db.Error!void {
    std.debug.assert(vault.valid_name(name));
    std.debug.assert(sealed.len >= secrets.sealed_overhead);

    var statement = try connection.prepare(
        "INSERT INTO vaults (name, sealed, created_at) VALUES (?1, ?2, ?3) " ++
            "ON CONFLICT(name) DO NOTHING",
    );
    defer statement.finalize();

    try statement.bind_text(1, name);
    try statement.bind_blob(2, sealed);
    try statement.bind_int(3, now_ms);
    try statement.exec();
}
