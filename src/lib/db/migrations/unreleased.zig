const std = @import("std");
const db = @import("../../db.zig");

pub const one_way = false;

/// Who a record or a file is open to beyond its type's default: one row per record and
/// who, with a status (`model/access.zig`).
pub fn up(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS access (
        \\    id         TEXT PRIMARY KEY,
        \\    target     TEXT NOT NULL REFERENCES records(id) ON DELETE CASCADE,
        \\    who        TEXT NOT NULL,
        \\    status     TEXT NOT NULL,
        \\    created_at INTEGER NOT NULL,
        \\    updated_at INTEGER NOT NULL,
        \\    UNIQUE (target, who)
        \\) STRICT
    );
    try connection.exec("CREATE INDEX IF NOT EXISTS access_who ON access(who, status)");
    // A static rule's answers, kept until its plugin says they changed.
    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS access_answers (
        \\    rule        TEXT NOT NULL,
        \\    target      TEXT NOT NULL REFERENCES records(id) ON DELETE CASCADE,
        \\    open        INTEGER NOT NULL,
        \\    answered_at INTEGER NOT NULL,
        \\    PRIMARY KEY (rule, target)
        \\) STRICT
    );
    // Pages the server drew while an outside call made them wait, for Site Health.
    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS outside_waits (
        \\    app        TEXT NOT NULL,
        \\    page       TEXT NOT NULL,
        \\    plugin     TEXT NOT NULL,
        \\    operation  TEXT NOT NULL,
        \\    times      INTEGER NOT NULL,
        \\    longest_ms INTEGER NOT NULL,
        \\    last_at    INTEGER NOT NULL,
        \\    kept_at    INTEGER NOT NULL DEFAULT 0,
        \\    PRIMARY KEY (app, page, plugin, operation)
        \\) STRICT
    );

    std.debug.assert(try db.schema.has_column(connection, "access", "who"));
    std.debug.assert(try db.schema.has_column(connection, "access_answers", "open"));
    std.debug.assert(try db.schema.has_column(connection, "outside_waits", "kept_at"));
}
