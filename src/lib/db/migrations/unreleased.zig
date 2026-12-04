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

    // A job's time limit, and the answer an `.ephemeral` job gives whoever waits for it.
    if (!try db.schema.has_column(connection, "job_queue", "timeout_at")) {
        try connection.exec(
            "ALTER TABLE job_queue ADD COLUMN timeout_at INTEGER NOT NULL DEFAULT 0",
        );
    }

    if (!try db.schema.has_column(connection, "job_queue", "ticket")) {
        try connection.exec("ALTER TABLE job_queue ADD COLUMN ticket TEXT NOT NULL DEFAULT ''");
    }

    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS job_answers (
        \\    ticket       TEXT PRIMARY KEY,
        \\    plugin       TEXT NOT NULL,
        \\    name         TEXT NOT NULL,
        \\    state        TEXT NOT NULL CHECK (state IN ('pending', 'answered', 'failed')),
        \\    answer       TEXT NOT NULL DEFAULT '',
        \\    error        TEXT NOT NULL DEFAULT '',
        \\    asked_at     INTEGER NOT NULL,
        \\    timeout_at   INTEGER NOT NULL
        \\) STRICT
    );

    // A plugin's connections to accounts elsewhere (OAuth 2), their tokens sealed.
    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS connections (
        \\    plugin       TEXT NOT NULL,
        \\    name         TEXT NOT NULL,
        \\    status       TEXT NOT NULL CHECK (status IN ('connecting', 'connected', 'failed')),
        \\    message      TEXT NOT NULL DEFAULT '',
        \\    access       BLOB NOT NULL DEFAULT x'',
        \\    refresh      BLOB NOT NULL DEFAULT x'',
        \\    expires_at   INTEGER NOT NULL DEFAULT 0,
        \\    pending      BLOB NOT NULL DEFAULT x'',
        \\    connected_by TEXT NOT NULL DEFAULT '',
        \\    updated_at   INTEGER NOT NULL,
        \\    relay        TEXT NOT NULL DEFAULT '',
        \\    PRIMARY KEY (plugin, name)
        \\) STRICT
    );

    // A table made before connections went through relays.
    if (!try db.schema.has_column(connection, "connections", "relay")) {
        try connection.exec("ALTER TABLE connections ADD COLUMN relay TEXT NOT NULL DEFAULT ''");
    }

    try sign_in_codes(connection);
    std.debug.assert(try db.schema.has_column(connection, "job_queue", "ticket"));
    std.debug.assert(try db.schema.has_column(connection, "connections", "relay"));
    std.debug.assert(try db.schema.has_column(connection, "access", "who"));
    std.debug.assert(try db.schema.has_column(connection, "access_answers", "open"));
}

/// A sign-in link or code core made for a provider, single use, until it expires.
fn sign_in_codes(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS sign_in_codes (
        \\    code_hash  BLOB PRIMARY KEY,
        \\    provider   TEXT NOT NULL,
        \\    value      TEXT NOT NULL,
        \\    asked      INTEGER NOT NULL,
        \\    expires_at INTEGER NOT NULL
        \\) STRICT
    );
    try connection.exec(
        "CREATE INDEX IF NOT EXISTS sign_in_codes_expires_at ON sign_in_codes(expires_at)",
    );

    std.debug.assert(try db.schema.has_column(connection, "sign_in_codes", "asked"));
}
