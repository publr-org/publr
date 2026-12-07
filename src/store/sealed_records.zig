//! The `record_values` rows of a record sealed in its sender's browser: `~sealed` (its sealed
//! fields, base64, kept as `long`) and `~holder` (the key it needs, hex), beside its title's
//! rows. `~` is in no field's path, so neither is ever read as a value; they move, merge and
//! go with the record as its other rows do.
const std = @import("std");
const db = @import("../lib/db.zig");

pub const sealed_field = "~sealed";
pub const holder_field = "~holder";
/// Most records one key's listing gives.
pub const held_max: u32 = 200;

/// What a record sealed end to end keeps of itself.
pub const Kept = struct {
    sealed: []const u8,
    holder: []const u8,
};

/// Puts the sealed rows into `slot` of the record, in place of any there.
pub fn put(
    connection: *db.Db,
    record_id: []const u8,
    slot: []const u8,
    type_id: []const u8,
    kept: Kept,
) db.Error!void {
    std.debug.assert(record_id.len > 0);
    std.debug.assert(kept.sealed.len > 0 and kept.holder.len > 0);

    var drop = try connection.prepare(
        "DELETE FROM record_values WHERE record = ?1 AND slot = ?2 AND field IN (?3, ?4)",
    );
    defer drop.finalize();

    try drop.bind_text(1, record_id);
    try drop.bind_text(2, slot);
    try drop.bind_text(3, sealed_field);
    try drop.bind_text(4, holder_field);
    try drop.exec();

    var insert = try connection.prepare(
        "INSERT INTO record_values (record, slot, type_id, field, ordinal, kind, value) " ++
            "VALUES (?1, ?2, ?3, ?4, 0, ?5, ?6)",
    );
    defer insert.finalize();

    const rows = [_][3][]const u8{
        .{ sealed_field, "long", kept.sealed },
        .{ holder_field, "text", kept.holder },
    };

    for (rows) |row| {
        insert.reset();
        try insert.bind_text(1, record_id);
        try insert.bind_text(2, slot);
        try insert.bind_text(3, type_id);
        try insert.bind_text(4, row[0]);
        try insert.bind_text(5, row[1]);
        try insert.bind_text(6, row[2]);
        try insert.exec();
    }
}

/// The sealed rows of a record, from any of its slots (they never change once kept); null
/// for a record that has none.
pub fn of(connection: *db.Db, arena: std.mem.Allocator, record_id: []const u8) db.Error!?Kept {
    std.debug.assert(record_id.len > 0);
    std.debug.assert(sealed_field[0] == '~');

    var select = try connection.prepare(
        "SELECT sealed.value AS sealed, holder.value AS holder FROM record_values sealed " ++
            "JOIN record_values holder ON holder.record = sealed.record " ++
            "AND holder.slot = sealed.slot AND holder.field = ?3 " ++
            "WHERE sealed.record = ?1 AND sealed.field = ?2 " ++
            "ORDER BY sealed.slot = 'live' DESC LIMIT 1",
    );
    defer select.finalize();

    try select.bind_text(1, record_id);
    try select.bind_text(2, sealed_field);
    try select.bind_text(3, holder_field);

    if (!try select.step()) {
        return null;
    }

    return try select.read(Kept, arena);
}

/// A record one key holds.
pub const Held = struct {
    record: []const u8,
    sealed: []const u8,
};

/// The live records of `type_id` sealed with the key whose holder is `holder` (hex), newest
/// first.
pub fn held_by(
    connection: *db.Db,
    arena: std.mem.Allocator,
    type_id: []const u8,
    holder: []const u8,
) db.Error![]const Held {
    std.debug.assert(type_id.len > 0);
    std.debug.assert(holder.len > 0);

    var select = try connection.prepare(
        "SELECT holder.record AS record, sealed.value AS sealed FROM record_values holder " ++
            "JOIN record_values sealed ON sealed.record = holder.record " ++
            "AND sealed.slot = 'live' AND sealed.field = ?4 " ++
            "WHERE holder.type_id = ?1 AND holder.field = ?2 AND holder.value = ?3 " ++
            "AND holder.slot = 'live' AND holder.kind <> 'long' " ++
            "ORDER BY holder.record DESC LIMIT ?5",
    );
    defer select.finalize();

    try select.bind_text(1, type_id);
    try select.bind_text(2, holder_field);
    try select.bind_text(3, holder);
    try select.bind_text(4, sealed_field);
    try select.bind_int(5, held_max);

    var held: std.ArrayList(Held) = .empty;

    while (try select.step()) {
        held.append(arena, try select.read(Held, arena)) catch return error.OutOfMemory;
    }

    std.debug.assert(held.items.len <= held_max);

    return held.items;
}
