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

    // A job's time limit, and the result a job that returns a value keeps.
    if (!try db.schema.has_column(connection, "job_queue", "timeout_at")) {
        try connection.exec(
            "ALTER TABLE job_queue ADD COLUMN timeout_at INTEGER NOT NULL DEFAULT 0",
        );
    }

    if (!try db.schema.has_column(connection, "job_queue", "ticket")) {
        try connection.exec("ALTER TABLE job_queue ADD COLUMN ticket TEXT NOT NULL DEFAULT ''");
    }

    // The run of background work a job declared with `.work` reports to.
    if (!try db.schema.has_column(connection, "job_queue", "work")) {
        try connection.exec("ALTER TABLE job_queue ADD COLUMN work INTEGER NOT NULL DEFAULT 0");
    }

    // A test run's stubbed outside answers (`job.run --fetched`).
    if (!try db.schema.has_column(connection, "job_queue", "fetched")) {
        try connection.exec("ALTER TABLE job_queue ADD COLUMN fetched TEXT NOT NULL DEFAULT ''");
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

    // Jobs no longer follow a record's datetime field (`.due`): a plugin queues them.
    try connection.exec("DROP TABLE IF EXISTS job_due");
    try connection.exec("DROP TABLE IF EXISTS job_due_internal");

    try connections(connection);
    try sign_in_codes(connection);
    try merge_tables(connection);
    try vaults(connection);
    try vault_holders(connection);
    try approvals(connection);
    try background_work(connection);
    std.debug.assert(try db.schema.has_column(connection, "job_queue", "ticket"));
    std.debug.assert(try db.schema.has_column(connection, "job_queue", "fetched"));
    std.debug.assert(try db.schema.has_column(connection, "connections", "relay"));
    std.debug.assert(try db.schema.has_column(connection, "access", "who"));
    std.debug.assert(try db.schema.has_column(connection, "access_answers", "open"));
    std.debug.assert(try db.schema.has_column(connection, "vault_members", "key_id"));
    std.debug.assert(try db.schema.has_column(connection, "vault_roles", "holder"));
}

/// End-to-end vaults' people: each person's key pair (its private half locked by their
/// passkey, opened only on their device) and, for each vault a plugin opened (a chat's
/// conversation), its key wrapped for each member's public key.
fn vault_holders(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    // Made before a person could have a key per browser: each person's one key is kept, by
    // its id, and so is everything wrapped for it.
    const early = try db.schema.has_column(connection, "person_keys", "public_key") and
        !try db.schema.has_column(connection, "person_keys", "key_id");

    if (early) {
        try keys_per_browser(connection);
    }

    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS person_keys (
        \\    user_id    TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        \\    key_id     TEXT NOT NULL,
        \\    public_key TEXT NOT NULL,
        \\    locked     TEXT NOT NULL,
        \\    credential TEXT NOT NULL,
        \\    salt       TEXT NOT NULL,
        \\    created_at INTEGER NOT NULL,
        \\    PRIMARY KEY (user_id, key_id)
        \\) STRICT
    );
    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS vault_members (
        \\    vault      TEXT NOT NULL,
        \\    instance   TEXT NOT NULL,
        \\    user_id    TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        \\    key_id     TEXT NOT NULL,
        \\    wrapped    TEXT NOT NULL,
        \\    added_by   TEXT NOT NULL,
        \\    added_at   INTEGER NOT NULL,
        \\    PRIMARY KEY (vault, instance, user_id, key_id)
        \\) STRICT
    );
    try connection.exec(
        "CREATE INDEX IF NOT EXISTS vault_members_user ON vault_members(user_id, vault)",
    );
    try role_keys(connection);
    try keys_per_browser_copied(connection);
}

/// Moves the early tables, one key per person, to a key per browser: each key named by its
/// id (the first 16 bytes of the public key's SHA-256, hex), and the rows wrapped for it
/// named by the same id.
fn keys_per_browser(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    const tables = [_][]const u8{ "person_keys", "vault_members", "role_key_holders" };

    inline for (tables) |table| {
        if (try db.schema.has_column(connection, table, "user_id")) {
            try connection.exec("ALTER TABLE " ++ table ++
                " ADD COLUMN key_id TEXT NOT NULL DEFAULT ''");
        }
    }

    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();

    const Early = struct {
        user_id: []const u8,
        public_key: []const u8,
    };
    var found: std.ArrayList(Early) = .empty;

    // Read whole before anything is written: the table read is one of those updated.
    {
        var select = try connection.prepare("SELECT user_id, public_key FROM person_keys");
        defer select.finalize();

        while (try select.step()) {
            const row = try select.read(Early, arena_state.allocator());

            found.append(arena_state.allocator(), row) catch return error.OutOfMemory;
        }
    }

    for (found.items) |row| {
        var digest: [32]u8 = undefined;

        std.crypto.hash.sha2.Sha256.hash(row.public_key, &digest, .{});

        const key_id = std.fmt.bytesToHex(digest[0..16].*, .lower);

        inline for (tables) |table| {
            if (try db.schema.has_column(connection, table, "user_id")) {
                var statement = try connection.prepare("UPDATE " ++ table ++
                    " SET key_id = ?1 WHERE user_id = ?2");
                defer statement.finalize();

                try statement.bind_text(1, &key_id);
                try statement.bind_text(2, row.user_id);
                try statement.exec();
            }
        }
    }

    // The keys of each table become part of its primary key: each table made again.
    inline for (tables) |table| {
        if (try db.schema.has_column(connection, table, "user_id")) {
            try connection.exec("ALTER TABLE " ++ table ++ " RENAME TO " ++ table ++ "_early");
        }
    }

    try connection.exec("DROP INDEX IF EXISTS vault_members_user");
}

/// Copies the early tables' rows into the new ones and drops them.
fn keys_per_browser_copied(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    // Each table's columns, named: the early ones have `key_id` last.
    const copies = [_][3][:0]const u8{
        .{
            "person_keys_early",
            "INSERT OR IGNORE INTO person_keys (user_id, key_id, public_key, locked, " ++
                "credential, salt, created_at) SELECT user_id, key_id, public_key, locked, " ++
                "credential, salt, created_at FROM person_keys_early",
            "DROP TABLE person_keys_early",
        },
        .{
            "vault_members_early",
            "INSERT OR IGNORE INTO vault_members (vault, instance, user_id, key_id, wrapped, " ++
                "added_by, added_at) SELECT vault, instance, user_id, key_id, wrapped, " ++
                "added_by, added_at FROM vault_members_early",
            "DROP TABLE vault_members_early",
        },
        .{
            "role_key_holders_early",
            "INSERT OR IGNORE INTO role_key_holders (role, user_id, key_id, wrapped, " ++
                "added_by, added_at) SELECT role, user_id, key_id, wrapped, added_by, " ++
                "added_at FROM role_key_holders_early",
            "DROP TABLE role_key_holders_early",
        },
    };

    inline for (copies) |copy| {
        if (try db.schema.has_column(connection, copy[0], "key_id")) {
            try connection.exec(copy[1]);
            try connection.exec(copy[2]);
        }
    }
}

/// Roles holding end-to-end vaults: each role's key pair (its private half wrapped for each
/// person holding the role), and each vault's key wrapped for the roles let in, beside the
/// fingerprint of the vault's key that finds the vault from what it sealed.
fn role_keys(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS role_keys (
        \\    role            TEXT PRIMARY KEY,
        \\    public_key      TEXT NOT NULL,
        \\    made_by         TEXT NOT NULL,
        \\    made_at         INTEGER NOT NULL,
        \\    next_public_key TEXT NOT NULL DEFAULT ''
        \\) STRICT
    );

    if (!try db.schema.has_column(connection, "role_keys", "next_public_key")) {
        try connection.exec(
            "ALTER TABLE role_keys ADD COLUMN next_public_key TEXT NOT NULL DEFAULT ''",
        );
    }

    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS role_key_next (
        \\    role       TEXT NOT NULL,
        \\    user_id    TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        \\    key_id     TEXT NOT NULL,
        \\    wrapped    TEXT NOT NULL,
        \\    added_by   TEXT NOT NULL,
        \\    added_at   INTEGER NOT NULL,
        \\    PRIMARY KEY (role, user_id, key_id)
        \\) STRICT
    );
    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS role_key_holders (
        \\    role       TEXT NOT NULL,
        \\    user_id    TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        \\    key_id     TEXT NOT NULL,
        \\    wrapped    TEXT NOT NULL,
        \\    added_by   TEXT NOT NULL,
        \\    added_at   INTEGER NOT NULL,
        \\    PRIMARY KEY (role, user_id, key_id)
        \\) STRICT
    );
    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS vault_roles (
        \\    vault      TEXT NOT NULL,
        \\    instance   TEXT NOT NULL,
        \\    role       TEXT NOT NULL,
        \\    wrapped    TEXT NOT NULL,
        \\    holder     TEXT NOT NULL,
        \\    added_by   TEXT NOT NULL,
        \\    added_at   INTEGER NOT NULL,
        \\    next_wrapped TEXT NOT NULL DEFAULT '',
        \\    PRIMARY KEY (vault, instance, role)
        \\) STRICT
    );

    if (!try db.schema.has_column(connection, "vault_roles", "next_wrapped")) {
        try connection.exec(
            "ALTER TABLE vault_roles ADD COLUMN next_wrapped TEXT NOT NULL DEFAULT ''",
        );
    }

    try connection.exec(
        "CREATE INDEX IF NOT EXISTS vault_roles_holder ON vault_roles(holder)",
    );
}

/// What a device asked a plugin to be granted that only its person may grant.
fn approvals(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS approvals (
        \\    id              TEXT PRIMARY KEY,
        \\    user_id         TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        \\    device_id       TEXT NOT NULL,
        \\    device_name     TEXT NOT NULL DEFAULT '',
        \\    conversation_id TEXT NOT NULL DEFAULT '',
        \\    state           TEXT NOT NULL,
        \\    created_at      INTEGER NOT NULL,
        \\    decided_by      TEXT NOT NULL DEFAULT '',
        \\    decided_at      INTEGER NOT NULL DEFAULT 0
        \\) STRICT
    );
    try connection.exec(
        "CREATE INDEX IF NOT EXISTS approvals_user ON approvals(user_id, state, created_at)",
    );
    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS approval_items (
        \\    approval_id TEXT NOT NULL REFERENCES approvals(id) ON DELETE CASCADE,
        \\    position    INTEGER NOT NULL,
        \\    plugin      TEXT NOT NULL,
        \\    key         TEXT NOT NULL,
        \\    sentence    TEXT NOT NULL,
        \\    input       TEXT NOT NULL,
        \\    state       TEXT NOT NULL,
        \\    message     TEXT NOT NULL DEFAULT '',
        \\    PRIMARY KEY (approval_id, position)
        \\) STRICT
    );
    std.debug.assert(try db.schema.has_column(connection, "approval_items", "input"));
    try agent_sessions(connection);
}

/// Each agent window's session and the mode its person chose for it; the session an
/// approval was asked in.
fn agent_sessions(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    if (!try db.schema.has_column(connection, "approvals", "session_id")) {
        try connection.exec(
            "ALTER TABLE approvals ADD COLUMN session_id TEXT NOT NULL DEFAULT ''",
        );
    }

    // Before sessions only high-tier requests waited: what an older row holds is high.
    if (!try db.schema.has_column(connection, "approval_items", "tier")) {
        try connection.exec(
            "ALTER TABLE approval_items ADD COLUMN tier TEXT NOT NULL DEFAULT 'high'",
        );
    }

    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS agent_sessions (
        \\    id          TEXT PRIMARY KEY,
        \\    user_id     TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        \\    device_id   TEXT NOT NULL,
        \\    device_name TEXT NOT NULL DEFAULT '',
        \\    mode        TEXT NOT NULL DEFAULT '',
        \\    started_at  INTEGER NOT NULL,
        \\    chosen_by   TEXT NOT NULL DEFAULT '',
        \\    chosen_at   INTEGER NOT NULL DEFAULT 0
        \\) STRICT
    );
    try connection.exec("CREATE INDEX IF NOT EXISTS agent_sessions_user " ++
        "ON agent_sessions(user_id, started_at)");
    std.debug.assert(try db.schema.has_column(connection, "approvals", "session_id"));
}

/// Vaults Publr opens, their keys sealed with the project's key; and on each file who sent
/// it, the vault it is sealed in and the holder of the key that opens it.
fn vaults(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS vaults (
        \\    name       TEXT PRIMARY KEY,
        \\    sealed     BLOB NOT NULL,
        \\    created_at INTEGER NOT NULL
        \\) STRICT
    );

    if (!try db.schema.has_column(connection, "media", "sender")) {
        try connection.exec("ALTER TABLE media ADD COLUMN sender TEXT NOT NULL DEFAULT ''");
    }

    if (!try db.schema.has_column(connection, "media", "vault")) {
        try connection.exec("ALTER TABLE media ADD COLUMN vault TEXT NOT NULL DEFAULT ''");
    }

    if (!try db.schema.has_column(connection, "media", "holder")) {
        try connection.exec("ALTER TABLE media ADD COLUMN holder TEXT NOT NULL DEFAULT ''");
    }

    try connection.exec(
        "CREATE INDEX IF NOT EXISTS media_holder ON media(holder) WHERE holder != ''",
    );
    std.debug.assert(try db.schema.has_column(connection, "media", "holder"));
}

/// A plugin's connections to accounts elsewhere (OAuth 2), their tokens sealed.
fn connections(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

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
}

/// Merging's own: every unit state a merge read or made, kept once by hash; how people
/// settled a branch's conflicts, until it is merged; what its reviewers said, in the branch.
fn merge_tables(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS merge_states (
        \\    hash  TEXT PRIMARY KEY,
        \\    state TEXT NOT NULL
        \\) STRICT
    );
    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS merge_resolutions (
        \\    branch TEXT NOT NULL,
        \\    unit   TEXT NOT NULL,
        \\    part   TEXT NOT NULL,
        \\    take   TEXT NOT NULL,
        \\    chosen TEXT NOT NULL DEFAULT '',
        \\    ours   TEXT NOT NULL,
        \\    theirs TEXT NOT NULL,
        \\    at     INTEGER NOT NULL,
        \\    by     TEXT,
        \\    PRIMARY KEY (branch, unit, part)
        \\) STRICT
    );
    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS merge_reviews (
        \\    id     INTEGER PRIMARY KEY,
        \\    branch TEXT NOT NULL,
        \\    status TEXT NOT NULL,
        \\    body   TEXT NOT NULL DEFAULT '',
        \\    seq    INTEGER NOT NULL,
        \\    at     INTEGER NOT NULL,
        \\    by     TEXT
        \\) STRICT
    );
    try connection.exec(
        "CREATE INDEX IF NOT EXISTS merge_reviews_branch ON merge_reviews (branch, id)",
    );

    std.debug.assert(try db.schema.has_column(connection, "merge_reviews", "seq"));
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

/// Background work: each run of work done away from a request, and its failed items.
fn background_work(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    // A table made before runs could be `stopped` or were for a person refuses those: made
    // again, as what it held is only the runs' history.
    var older = try connection.prepare(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'background_work' " ++
            "AND sql NOT LIKE '%for_person%'",
    );
    const made_before = older.step();

    older.finalize();

    if (try made_before) {
        try connection.exec("DROP TABLE IF EXISTS background_work_failures");
        try connection.exec("DROP TABLE background_work");
    }

    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS background_work (
        \\    id          INTEGER PRIMARY KEY,
        \\    label       TEXT NOT NULL,
        \\    cause       TEXT NOT NULL DEFAULT '',
        \\    owner       TEXT NOT NULL DEFAULT '',
        \\    for_person  TEXT NOT NULL DEFAULT '',
        \\    state       TEXT NOT NULL CHECK (state IN ('running', 'done', 'failed', 'stopped')),
        \\    done        INTEGER NOT NULL DEFAULT 0,
        \\    total       INTEGER NOT NULL DEFAULT 0,
        \\    failed      INTEGER NOT NULL DEFAULT 0,
        \\    started_at  INTEGER NOT NULL,
        \\    updated_at  INTEGER NOT NULL,
        \\    finished_at INTEGER NOT NULL DEFAULT 0
        \\) STRICT
    );
    try connection.exec(
        "CREATE INDEX IF NOT EXISTS background_work_state ON background_work (state, id)",
    );
    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS background_work_failures (
        \\    work   INTEGER NOT NULL REFERENCES background_work(id) ON DELETE CASCADE,
        \\    item   TEXT NOT NULL,
        \\    reason TEXT NOT NULL
        \\) STRICT
    );
    try connection.exec(
        "CREATE INDEX IF NOT EXISTS background_work_failures_work " ++
            "ON background_work_failures (work)",
    );
    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS notifications (
        \\    id         INTEGER PRIMARY KEY,
        \\    owner      TEXT NOT NULL DEFAULT '',
        \\    title      TEXT NOT NULL,
        \\    text       TEXT NOT NULL DEFAULT '',
        \\    link       TEXT NOT NULL DEFAULT '',
        \\    for_person TEXT NOT NULL DEFAULT '',
        \\    for_role   TEXT NOT NULL DEFAULT '',
        \\    created_at INTEGER NOT NULL
        \\) STRICT
    );
    std.debug.assert(try db.schema.has_column(connection, "background_work", "finished_at"));
}
