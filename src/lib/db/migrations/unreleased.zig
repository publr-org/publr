const std = @import("std");
const db = @import("../../db.zig");

pub const one_way = false;

/// The moves of what the site kept under a plugin's old names to its new ones (`.renamed`):
/// each old name moves once. The moves themselves are made as each plugin that renamed
/// something starts, since only the plugin knows its old names.
pub fn up(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS renamed (
        \\    kind     TEXT NOT NULL,
        \\    scope    TEXT NOT NULL,
        \\    old_name TEXT NOT NULL,
        \\    new_name TEXT NOT NULL,
        \\    plugin   TEXT NOT NULL,
        \\    moved_at INTEGER NOT NULL,
        \\    PRIMARY KEY (kind, scope, old_name)
        \\) STRICT
    );

    std.debug.assert(try db.schema.has_table(connection, "renamed"));
}
