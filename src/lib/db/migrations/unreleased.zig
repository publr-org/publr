const std = @import("std");
const db = @import("../../db.zig");

pub const one_way = false;

/// The state the last merge written here left each unit in.
pub fn up(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS merge_held (
        \\    unit TEXT PRIMARY KEY,
        \\    hash TEXT NOT NULL
        \\) STRICT
    );

    std.debug.assert(try db.schema.has_table(connection, "merge_held"));
}
