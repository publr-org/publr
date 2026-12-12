CREATE TABLE IF NOT EXISTS settings (
    key        TEXT PRIMARY KEY,
    value      TEXT NOT NULL,
    updated_at INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS migrations (
    source     TEXT NOT NULL,
    name       TEXT NOT NULL,
    sha256     TEXT NOT NULL,
    one_way    INTEGER NOT NULL DEFAULT 0,
    applied_ms INTEGER NOT NULL,
    PRIMARY KEY (source, name)
) STRICT;

CREATE TABLE IF NOT EXISTS users (
    id                         TEXT PRIMARY KEY,
    email                      TEXT NOT NULL UNIQUE,
    display_name               TEXT NOT NULL,
    password_hash              TEXT,
    password_token_hash        BLOB,
    password_token_expires_at  INTEGER,
    created_at                 INTEGER NOT NULL,
    updated_at                 INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS user_types (
    user_id   TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    user_type TEXT NOT NULL,
    PRIMARY KEY (user_id, user_type)
) STRICT;

CREATE INDEX IF NOT EXISTS user_types_user_type ON user_types(user_type, user_id);

CREATE TABLE IF NOT EXISTS user_roles (
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    role    TEXT NOT NULL,
    PRIMARY KEY (user_id, role)
) STRICT;

CREATE INDEX IF NOT EXISTS user_roles_role ON user_roles(role, user_id);

CREATE TABLE IF NOT EXISTS roles (
    name        TEXT PRIMARY KEY,
    label       TEXT NOT NULL,
    description TEXT NOT NULL DEFAULT '',
    owner       TEXT NOT NULL DEFAULT '',
    created_at  INTEGER NOT NULL,
    updated_at  INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS role_grants (
    role    TEXT NOT NULL REFERENCES roles(name) ON DELETE CASCADE,
    pattern TEXT NOT NULL,
    PRIMARY KEY (role, pattern)
) STRICT;

CREATE TABLE IF NOT EXISTS role_declarations (
    owner   TEXT NOT NULL,
    role    TEXT NOT NULL,
    pattern TEXT NOT NULL DEFAULT '',
    PRIMARY KEY (owner, role, pattern)
) STRICT;

CREATE INDEX IF NOT EXISTS role_declarations_role ON role_declarations(role, owner);

CREATE TABLE IF NOT EXISTS sessions (
    id          TEXT PRIMARY KEY,
    secret_hash BLOB NOT NULL,
    user_id     TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    expires_at  INTEGER NOT NULL,
    created_at  INTEGER NOT NULL
) STRICT;

CREATE INDEX IF NOT EXISTS sessions_user_id ON sessions(user_id);
CREATE INDEX IF NOT EXISTS sessions_expires_at ON sessions(expires_at);

CREATE TABLE IF NOT EXISTS sign_on_tokens (
    id         TEXT PRIMARY KEY,
    expires_at INTEGER NOT NULL
) STRICT;

CREATE INDEX IF NOT EXISTS sign_on_tokens_expires_at ON sign_on_tokens(expires_at);

CREATE TABLE IF NOT EXISTS sign_in_codes (
    code_hash  BLOB PRIMARY KEY,
    provider   TEXT NOT NULL,
    value      TEXT NOT NULL,
    asked      INTEGER NOT NULL,
    expires_at INTEGER NOT NULL
) STRICT;

CREATE INDEX IF NOT EXISTS sign_in_codes_expires_at ON sign_in_codes(expires_at);

CREATE TABLE IF NOT EXISTS devices (
    id           TEXT PRIMARY KEY,
    secret_hash  BLOB NOT NULL,
    user_id      TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    name         TEXT NOT NULL,
    scope        TEXT NOT NULL,
    created_at   INTEGER NOT NULL,
    last_used_at INTEGER NOT NULL,
    revoked_at   INTEGER
) STRICT;

CREATE INDEX IF NOT EXISTS devices_user_id ON devices(user_id, created_at);

CREATE TABLE IF NOT EXISTS device_requests (
    code_hash  BLOB PRIMARY KEY,
    user_code  TEXT NOT NULL UNIQUE,
    name       TEXT NOT NULL,
    scope      TEXT NOT NULL,
    state      TEXT NOT NULL,
    user_id    TEXT REFERENCES users(id) ON DELETE CASCADE,
    expires_at INTEGER NOT NULL,
    created_at INTEGER NOT NULL,
    client_id      TEXT NOT NULL DEFAULT '',
    redirect_uri   TEXT NOT NULL DEFAULT '',
    code_challenge TEXT NOT NULL DEFAULT '',
    client_state   TEXT NOT NULL DEFAULT ''
) STRICT;

CREATE INDEX IF NOT EXISTS device_requests_expires_at ON device_requests(expires_at);

CREATE TABLE IF NOT EXISTS identities (
    provider     TEXT NOT NULL,
    provider_id  TEXT NOT NULL,
    user_id      TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    email        TEXT,
    created_at   INTEGER NOT NULL,
    last_used_at INTEGER NOT NULL,
    PRIMARY KEY (provider, provider_id)
) STRICT;

CREATE INDEX IF NOT EXISTS identities_user_id ON identities(user_id);

CREATE TABLE IF NOT EXISTS content_types (
    id            TEXT PRIMARY KEY,
    handle        TEXT NOT NULL UNIQUE,
    name          TEXT NOT NULL,
    icon          TEXT NOT NULL,
    public        INTEGER NOT NULL,
    system        INTEGER NOT NULL,
    editor        TEXT NOT NULL,
    editor_config TEXT NOT NULL,
    definition    TEXT NOT NULL,
    created_at    INTEGER NOT NULL,
    updated_at    INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS records (
    id         TEXT PRIMARY KEY,
    type_id    TEXT NOT NULL REFERENCES content_types(id) ON DELETE CASCADE,
    status     TEXT NOT NULL,
    changed    INTEGER NOT NULL,
    version    INTEGER NOT NULL,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    created_by TEXT,
    updated_by TEXT,
    app        TEXT,
    trashed_from TEXT NOT NULL DEFAULT '',
    requested  TEXT NOT NULL DEFAULT '',
    requested_by TEXT,
    held_back  TEXT NOT NULL DEFAULT '',
    pending_held_back TEXT
) STRICT;

CREATE INDEX IF NOT EXISTS records_list ON records(type_id, status, updated_at);
CREATE INDEX IF NOT EXISTS records_app ON records(app, updated_at);
CREATE INDEX IF NOT EXISTS records_changed ON records(type_id, updated_at) WHERE changed = 1;
-- A type's records in id, created or updated order, each time as a query reads it (its
-- text: the second, then the ones with milliseconds before the one without, then the
-- milliseconds), so a page in that order is a walk, never a sort of every record.
CREATE INDEX IF NOT EXISTS records_by_id ON records(type_id, id);
CREATE INDEX IF NOT EXISTS records_by_created ON records(type_id, created_at / 1000,
    created_at % 1000 = 0, created_at % 1000, id);
CREATE INDEX IF NOT EXISTS records_by_updated ON records(type_id, updated_at / 1000,
    updated_at % 1000 = 0, updated_at % 1000, id);

CREATE TABLE IF NOT EXISTS access (
    id         TEXT PRIMARY KEY,
    target     TEXT NOT NULL REFERENCES records(id) ON DELETE CASCADE,
    who        TEXT NOT NULL,
    status     TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    UNIQUE (target, who)
) STRICT;

CREATE INDEX IF NOT EXISTS access_who ON access(who, status);

-- Who each type is open to by default (its definition's `access`), kept as rows so a read
-- never parses a definition per record.
CREATE TABLE IF NOT EXISTS type_access (
    type_id TEXT NOT NULL REFERENCES content_types(id) ON DELETE CASCADE,
    who     TEXT NOT NULL,
    PRIMARY KEY (type_id, who)
) STRICT, WITHOUT ROWID;
CREATE TRIGGER IF NOT EXISTS type_access_made AFTER INSERT ON content_types BEGIN
    INSERT OR IGNORE INTO type_access (type_id, who)
        SELECT NEW.id, value FROM json_each(NEW.definition, '$.access');
END;
CREATE TRIGGER IF NOT EXISTS type_access_changed
AFTER UPDATE OF definition ON content_types BEGIN
    DELETE FROM type_access WHERE type_id = NEW.id;
    INSERT OR IGNORE INTO type_access (type_id, who)
        SELECT NEW.id, value FROM json_each(NEW.definition, '$.access');
END;
CREATE TABLE IF NOT EXISTS access_answers (
    rule        TEXT NOT NULL,
    target      TEXT NOT NULL REFERENCES records(id) ON DELETE CASCADE,
    open        INTEGER NOT NULL,
    answered_at INTEGER NOT NULL,
    PRIMARY KEY (rule, target)
) STRICT;

CREATE TABLE IF NOT EXISTS record_values (
    record  TEXT NOT NULL REFERENCES records(id) ON DELETE CASCADE,
    slot    TEXT NOT NULL,
    type_id TEXT NOT NULL,
    field   TEXT NOT NULL,
    ordinal INTEGER NOT NULL,
    kind    TEXT NOT NULL,
    value   ANY NOT NULL,
    PRIMARY KEY (record, slot, field, ordinal),
    CHECK ((kind = 'int' AND typeof(value) = 'integer')
        OR (kind = 'real' AND typeof(value) = 'real')
        OR (kind IN ('text', 'ref', 'long') AND typeof(value) = 'text'))
) STRICT;

CREATE INDEX IF NOT EXISTS record_values_lookup
    ON record_values(type_id, field, value, record) WHERE slot = 'live' AND kind <> 'long';
CREATE INDEX IF NOT EXISTS record_values_referrers
    ON record_values(value) WHERE slot = 'live' AND kind = 'ref';
-- Every reference in the order Health reads them: a page of them is a seek.
CREATE INDEX IF NOT EXISTS record_values_links
    ON record_values(value, record, field) WHERE kind = 'ref';

-- How many records each type has (field '') and how many live values each of its own
-- fields has (ordinal 0; no references, long text or fields inside groups, which no query
-- orders by): a list in a field's order knows no record lacks the field when the two
-- match, without reading any. Kept by triggers on every write.
CREATE TABLE IF NOT EXISTS record_counts (
    type_id TEXT NOT NULL,
    field   TEXT NOT NULL,
    n       INTEGER NOT NULL,
    PRIMARY KEY (type_id, field)
) STRICT, WITHOUT ROWID;
CREATE TRIGGER IF NOT EXISTS record_counts_record_made AFTER INSERT ON records BEGIN
    INSERT INTO record_counts (type_id, field, n) VALUES (NEW.type_id, '', 1)
        ON CONFLICT (type_id, field) DO UPDATE SET n = n + 1;
END;
CREATE TRIGGER IF NOT EXISTS record_counts_record_gone AFTER DELETE ON records BEGIN
    UPDATE record_counts SET n = n - 1 WHERE type_id = OLD.type_id AND field = '';
END;
CREATE TRIGGER IF NOT EXISTS record_counts_record_retyped
AFTER UPDATE OF type_id ON records WHEN OLD.type_id <> NEW.type_id BEGIN
    UPDATE record_counts SET n = n - 1 WHERE type_id = OLD.type_id AND field = '';
    INSERT INTO record_counts (type_id, field, n) VALUES (NEW.type_id, '', 1)
        ON CONFLICT (type_id, field) DO UPDATE SET n = n + 1;
END;
CREATE TRIGGER IF NOT EXISTS record_counts_value_made AFTER INSERT ON record_values
WHEN NEW.slot = 'live' AND NEW.ordinal = 0 AND NEW.kind NOT IN ('ref', 'long')
    AND instr(NEW.field, '.') = 0 BEGIN
    INSERT INTO record_counts (type_id, field, n) VALUES (NEW.type_id, NEW.field, 1)
        ON CONFLICT (type_id, field) DO UPDATE SET n = n + 1;
END;
CREATE TRIGGER IF NOT EXISTS record_counts_value_gone AFTER DELETE ON record_values
WHEN OLD.slot = 'live' AND OLD.ordinal = 0 AND OLD.kind NOT IN ('ref', 'long')
    AND instr(OLD.field, '.') = 0 BEGIN
    UPDATE record_counts SET n = n - 1 WHERE type_id = OLD.type_id AND field = OLD.field;
END;
CREATE TRIGGER IF NOT EXISTS record_counts_value_moved AFTER UPDATE ON record_values
WHEN (OLD.slot = 'live' AND OLD.ordinal = 0)
    OR (NEW.slot = 'live' AND NEW.ordinal = 0) BEGIN
    UPDATE record_counts SET n = n - 1 WHERE OLD.slot = 'live' AND OLD.ordinal = 0
        AND OLD.kind NOT IN ('ref', 'long') AND instr(OLD.field, '.') = 0
        AND type_id = OLD.type_id AND field = OLD.field;
    INSERT INTO record_counts (type_id, field, n)
        SELECT NEW.type_id, NEW.field, 1 WHERE NEW.slot = 'live' AND NEW.ordinal = 0
        AND NEW.kind NOT IN ('ref', 'long') AND instr(NEW.field, '.') = 0
        ON CONFLICT (type_id, field) DO UPDATE SET n = n + 1;
END;

CREATE VIRTUAL TABLE IF NOT EXISTS record_search USING fts5(
    text,
    record UNINDEXED,
    slot UNINDEXED,
    type_id UNINDEXED,
    field UNINDEXED
);

CREATE TABLE IF NOT EXISTS taxonomies (
    id            TEXT PRIMARY KEY,
    handle        TEXT NOT NULL UNIQUE,
    name          TEXT NOT NULL,
    icon          TEXT NOT NULL,
    public        INTEGER NOT NULL,
    system        INTEGER NOT NULL,
    editor        TEXT NOT NULL,
    editor_config TEXT NOT NULL,
    definition    TEXT NOT NULL,
    created_at    INTEGER NOT NULL,
    updated_at    INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS terms (
    id         TEXT PRIMARY KEY,
    type_id    TEXT NOT NULL REFERENCES taxonomies(id) ON DELETE CASCADE,
    parent_id  TEXT REFERENCES terms(id) ON DELETE RESTRICT,
    status     TEXT NOT NULL,
    changed    INTEGER NOT NULL,
    version    INTEGER NOT NULL,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    created_by TEXT,
    updated_by TEXT,
    app        TEXT,
    trashed_from TEXT NOT NULL DEFAULT '',
    requested  TEXT NOT NULL DEFAULT '',
    requested_by TEXT,
    held_back  TEXT NOT NULL DEFAULT '',
    pending_held_back TEXT
) STRICT;

CREATE INDEX IF NOT EXISTS terms_list ON terms(type_id, status, updated_at);
CREATE INDEX IF NOT EXISTS terms_changed ON terms(type_id, updated_at) WHERE changed = 1;
CREATE INDEX IF NOT EXISTS terms_parent ON terms(parent_id);

CREATE TABLE IF NOT EXISTS term_values (
    record  TEXT NOT NULL REFERENCES terms(id) ON DELETE CASCADE,
    slot    TEXT NOT NULL,
    type_id TEXT NOT NULL,
    field   TEXT NOT NULL,
    ordinal INTEGER NOT NULL,
    kind    TEXT NOT NULL,
    value   ANY NOT NULL,
    PRIMARY KEY (record, slot, field, ordinal),
    CHECK ((kind = 'int' AND typeof(value) = 'integer')
        OR (kind = 'real' AND typeof(value) = 'real')
        OR (kind IN ('text', 'ref', 'long') AND typeof(value) = 'text'))
) STRICT;

CREATE INDEX IF NOT EXISTS term_values_lookup
    ON term_values(type_id, field, value, record) WHERE slot = 'live' AND kind <> 'long';
CREATE INDEX IF NOT EXISTS term_values_referrers
    ON term_values(value) WHERE slot = 'live' AND kind = 'ref';

CREATE VIRTUAL TABLE IF NOT EXISTS term_search USING fts5(
    text,
    record UNINDEXED,
    slot UNINDEXED,
    type_id UNINDEXED,
    field UNINDEXED
);

CREATE TABLE IF NOT EXISTS user_values (
    record  TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    slot    TEXT NOT NULL,
    type_id TEXT NOT NULL,
    field   TEXT NOT NULL,
    ordinal INTEGER NOT NULL,
    kind    TEXT NOT NULL,
    value   ANY NOT NULL,
    PRIMARY KEY (record, slot, field, ordinal),
    CHECK ((kind = 'int' AND typeof(value) = 'integer')
        OR (kind = 'real' AND typeof(value) = 'real')
        OR (kind IN ('text', 'ref', 'long') AND typeof(value) = 'text'))
) STRICT;

CREATE INDEX IF NOT EXISTS user_values_lookup
    ON user_values(type_id, field, value, record) WHERE slot = 'live' AND kind <> 'long';
CREATE INDEX IF NOT EXISTS user_values_referrers
    ON user_values(value) WHERE slot = 'live' AND kind = 'ref';

CREATE VIRTUAL TABLE IF NOT EXISTS user_search USING fts5(
    text,
    record UNINDEXED,
    slot UNINDEXED,
    type_id UNINDEXED,
    field UNINDEXED
);

CREATE TABLE IF NOT EXISTS record_terms (
    record   TEXT NOT NULL REFERENCES records(id) ON DELETE CASCADE,
    slot     TEXT NOT NULL,
    field    TEXT NOT NULL,
    term     TEXT NOT NULL REFERENCES terms(id) ON DELETE CASCADE,
    ordinal  INTEGER NOT NULL,
    explicit INTEGER NOT NULL,
    PRIMARY KEY (record, slot, field, term)
) STRICT;

CREATE INDEX IF NOT EXISTS record_terms_reverse ON record_terms(term, slot, record);

CREATE TABLE IF NOT EXISTS media (
    record      TEXT PRIMARY KEY REFERENCES records(id) ON DELETE CASCADE,
    filename    TEXT NOT NULL,
    mime_type   TEXT NOT NULL,
    size        INTEGER NOT NULL,
    width       INTEGER,
    height      INTEGER,
    storage_key TEXT NOT NULL UNIQUE,
    hash        TEXT NOT NULL,
    private     INTEGER NOT NULL,
    created_at  INTEGER NOT NULL,
    unreviewed  INTEGER NOT NULL DEFAULT 0,
    missing     INTEGER NOT NULL DEFAULT 0,
    pending     INTEGER NOT NULL DEFAULT 0,
    sender      TEXT NOT NULL DEFAULT '',
    vault       TEXT NOT NULL DEFAULT '',
    holder      TEXT NOT NULL DEFAULT ''
) STRICT;

CREATE INDEX IF NOT EXISTS media_created ON media(created_at, record);
CREATE INDEX IF NOT EXISTS media_hash ON media(hash);
CREATE INDEX IF NOT EXISTS media_holder ON media(holder) WHERE holder != '';

CREATE TABLE IF NOT EXISTS vaults (
    name       TEXT PRIMARY KEY,
    sealed     BLOB NOT NULL,
    created_at INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS person_keys (
    user_id    TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    key_id     TEXT NOT NULL,
    public_key TEXT NOT NULL,
    locked     TEXT NOT NULL,
    credential TEXT NOT NULL,
    salt       TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (user_id, key_id)
) STRICT;

CREATE TABLE IF NOT EXISTS vault_members (
    vault      TEXT NOT NULL,
    instance   TEXT NOT NULL,
    user_id    TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    key_id     TEXT NOT NULL,
    wrapped    TEXT NOT NULL,
    added_by   TEXT NOT NULL,
    added_at   INTEGER NOT NULL,
    PRIMARY KEY (vault, instance, user_id, key_id)
) STRICT;
CREATE INDEX IF NOT EXISTS vault_members_user ON vault_members(user_id, vault);

CREATE TABLE IF NOT EXISTS role_keys (
    role            TEXT PRIMARY KEY,
    public_key      TEXT NOT NULL,
    made_by         TEXT NOT NULL,
    made_at         INTEGER NOT NULL,
    next_public_key TEXT NOT NULL DEFAULT ''
) STRICT;

CREATE TABLE IF NOT EXISTS role_key_next (
    role       TEXT NOT NULL,
    user_id    TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    key_id     TEXT NOT NULL,
    wrapped    TEXT NOT NULL,
    added_by   TEXT NOT NULL,
    added_at   INTEGER NOT NULL,
    PRIMARY KEY (role, user_id, key_id)
) STRICT;

CREATE TABLE IF NOT EXISTS role_key_holders (
    role       TEXT NOT NULL,
    user_id    TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    key_id     TEXT NOT NULL,
    wrapped    TEXT NOT NULL,
    added_by   TEXT NOT NULL,
    added_at   INTEGER NOT NULL,
    PRIMARY KEY (role, user_id, key_id)
) STRICT;

CREATE TABLE IF NOT EXISTS vault_roles (
    vault      TEXT NOT NULL,
    instance   TEXT NOT NULL,
    role       TEXT NOT NULL,
    wrapped    TEXT NOT NULL,
    holder     TEXT NOT NULL,
    added_by   TEXT NOT NULL,
    added_at   INTEGER NOT NULL,
    next_wrapped TEXT NOT NULL DEFAULT '',
    PRIMARY KEY (vault, instance, role)
) STRICT;
CREATE INDEX IF NOT EXISTS vault_roles_holder ON vault_roles(holder);

CREATE TABLE IF NOT EXISTS views (
    id         TEXT PRIMARY KEY,
    user_id    TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    name       TEXT NOT NULL,
    query      TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
) STRICT;

CREATE INDEX IF NOT EXISTS views_user ON views(user_id, name);

CREATE TABLE IF NOT EXISTS rail_pins (
    user_id   TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    plugin    TEXT NOT NULL DEFAULT '',
    page      TEXT NOT NULL,
    position  INTEGER NOT NULL,
    pinned_at INTEGER NOT NULL,
    hidden    INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (user_id, plugin, page)
) STRICT;

CREATE TABLE IF NOT EXISTS shared_rail_pins (
    plugin    TEXT NOT NULL DEFAULT '',
    page      TEXT NOT NULL,
    position  INTEGER NOT NULL,
    pinned_at INTEGER NOT NULL,
    PRIMARY KEY (plugin, page)
) STRICT;

CREATE TABLE IF NOT EXISTS shared_views (
    id         TEXT PRIMARY KEY,
    name       TEXT NOT NULL,
    query      TEXT NOT NULL,
    created_by TEXT NOT NULL DEFAULT '',
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS default_views (
    user_id    TEXT REFERENCES users(id) ON DELETE CASCADE,
    type_id    TEXT NOT NULL REFERENCES content_types(id) ON DELETE CASCADE,
    query      TEXT NOT NULL,
    updated_by TEXT NOT NULL DEFAULT '',
    updated_at INTEGER NOT NULL
) STRICT;

CREATE UNIQUE INDEX IF NOT EXISTS default_views_owner
    ON default_views (ifnull(user_id, ''), type_id);

CREATE TABLE IF NOT EXISTS ai_conversations (
    id            TEXT PRIMARY KEY,
    user_id       TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    prompt        TEXT NOT NULL,
    provider      TEXT NOT NULL,
    model         TEXT NOT NULL,
    scope         TEXT NOT NULL,
    state         TEXT NOT NULL,
    answer        TEXT NOT NULL DEFAULT '',
    device_id     TEXT NOT NULL DEFAULT '',
    input_tokens  INTEGER NOT NULL DEFAULT 0,
    output_tokens INTEGER NOT NULL DEFAULT 0,
    created_at    INTEGER NOT NULL,
    updated_at    INTEGER NOT NULL,
    draft         TEXT NOT NULL DEFAULT '',
    cached_tokens INTEGER NOT NULL DEFAULT 0
) STRICT;

CREATE INDEX IF NOT EXISTS ai_conversations_user ON ai_conversations(user_id, created_at);

CREATE TABLE IF NOT EXISTS secrets (
    name       TEXT PRIMARY KEY,
    sealed     BLOB NOT NULL,
    updated_at INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS connections (
    plugin       TEXT NOT NULL,
    name         TEXT NOT NULL,
    status       TEXT NOT NULL CHECK (status IN ('connecting', 'connected', 'failed')),
    message      TEXT NOT NULL DEFAULT '',
    access       BLOB NOT NULL DEFAULT x'',
    refresh      BLOB NOT NULL DEFAULT x'',
    expires_at   INTEGER NOT NULL DEFAULT 0,
    pending      BLOB NOT NULL DEFAULT x'',
    connected_by TEXT NOT NULL DEFAULT '',
    updated_at   INTEGER NOT NULL,
    relay        TEXT NOT NULL DEFAULT '',
    PRIMARY KEY (plugin, name)
) STRICT;

CREATE TABLE IF NOT EXISTS ai_steps (
    conversation_id TEXT NOT NULL REFERENCES ai_conversations(id) ON DELETE CASCADE,
    position        INTEGER NOT NULL,
    kind            TEXT NOT NULL,
    summary         TEXT NOT NULL,
    detail          TEXT NOT NULL,
    failed          INTEGER NOT NULL DEFAULT 0,
    href            TEXT NOT NULL DEFAULT '',
    at              INTEGER NOT NULL,
    PRIMARY KEY (conversation_id, position)
) STRICT;

CREATE TABLE IF NOT EXISTS ai_pictures (
    conversation_id TEXT NOT NULL REFERENCES ai_conversations(id) ON DELETE CASCADE,
    asked           INTEGER NOT NULL,
    ordinal         INTEGER NOT NULL,
    media_key       TEXT NOT NULL,
    PRIMARY KEY (conversation_id, asked, ordinal)
) STRICT;

CREATE TABLE IF NOT EXISTS ai_activity (
    conversation_id TEXT PRIMARY KEY REFERENCES ai_conversations(id) ON DELETE CASCADE,
    doing           TEXT NOT NULL,
    since           INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS ai_browsers (
    conversation_id TEXT PRIMARY KEY REFERENCES ai_conversations(id) ON DELETE CASCADE,
    ready_at        INTEGER NOT NULL DEFAULT 0,
    number          INTEGER NOT NULL DEFAULT 0,
    state           TEXT NOT NULL DEFAULT 'idle',
    call            TEXT NOT NULL DEFAULT '',
    answer          TEXT NOT NULL DEFAULT '',
    failed          INTEGER NOT NULL DEFAULT 0,
    picture         TEXT NOT NULL DEFAULT ''
) STRICT;

CREATE TABLE IF NOT EXISTS removals (
    id              TEXT PRIMARY KEY,
    user_id         TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    device_id       TEXT NOT NULL DEFAULT '',
    conversation_id TEXT NOT NULL DEFAULT '',
    state           TEXT NOT NULL,
    created_at      INTEGER NOT NULL,
    updated_at      INTEGER NOT NULL
) STRICT;

CREATE INDEX IF NOT EXISTS removals_user ON removals(user_id, state, created_at);

CREATE TABLE IF NOT EXISTS removal_items (
    removal_id TEXT NOT NULL REFERENCES removals(id) ON DELETE CASCADE,
    position   INTEGER NOT NULL,
    operation  TEXT NOT NULL,
    input      TEXT NOT NULL,
    label      TEXT NOT NULL,
    detail     TEXT NOT NULL DEFAULT '',
    blocked    TEXT NOT NULL DEFAULT '',
    state      TEXT NOT NULL,
    message    TEXT NOT NULL DEFAULT '',
    PRIMARY KEY (removal_id, position)
) STRICT;

CREATE TABLE IF NOT EXISTS approvals (
    id              TEXT PRIMARY KEY,
    user_id         TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    device_id       TEXT NOT NULL,
    device_name     TEXT NOT NULL DEFAULT '',
    conversation_id TEXT NOT NULL DEFAULT '',
    state           TEXT NOT NULL,
    created_at      INTEGER NOT NULL,
    decided_by      TEXT NOT NULL DEFAULT '',
    decided_at      INTEGER NOT NULL DEFAULT 0,
    session_id      TEXT NOT NULL DEFAULT ''
) STRICT;

CREATE INDEX IF NOT EXISTS approvals_user ON approvals(user_id, state, created_at);

CREATE TABLE IF NOT EXISTS agent_sessions (
    id          TEXT PRIMARY KEY,
    user_id     TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    device_id   TEXT NOT NULL,
    device_name TEXT NOT NULL DEFAULT '',
    mode        TEXT NOT NULL DEFAULT '',
    started_at  INTEGER NOT NULL,
    chosen_by   TEXT NOT NULL DEFAULT '',
    chosen_at   INTEGER NOT NULL DEFAULT 0
) STRICT;

CREATE INDEX IF NOT EXISTS agent_sessions_user ON agent_sessions(user_id, started_at);

CREATE TABLE IF NOT EXISTS approval_items (
    approval_id TEXT NOT NULL REFERENCES approvals(id) ON DELETE CASCADE,
    position    INTEGER NOT NULL,
    plugin      TEXT NOT NULL,
    key         TEXT NOT NULL,
    sentence    TEXT NOT NULL,
    input       TEXT NOT NULL,
    state       TEXT NOT NULL,
    message     TEXT NOT NULL DEFAULT '',
    tier        TEXT NOT NULL DEFAULT 'high',
    PRIMARY KEY (approval_id, position)
) STRICT;

CREATE TABLE IF NOT EXISTS trash (
    id              TEXT PRIMARY KEY,
    kind            TEXT NOT NULL,
    key             TEXT NOT NULL,
    label           TEXT NOT NULL,
    removed_by      TEXT NOT NULL DEFAULT '',
    device_id       TEXT NOT NULL DEFAULT '',
    conversation_id TEXT NOT NULL DEFAULT '',
    removed_at      INTEGER NOT NULL,
    keep_until      INTEGER NOT NULL,
    copy            TEXT NOT NULL,
    files           TEXT NOT NULL DEFAULT ''
) STRICT;

CREATE INDEX IF NOT EXISTS trash_removed ON trash(removed_at);

CREATE TABLE IF NOT EXISTS health_kept (
    target  TEXT NOT NULL,
    app     TEXT NOT NULL,
    reason  TEXT NOT NULL,
    holders INTEGER NOT NULL,
    kept_at INTEGER NOT NULL,
    PRIMARY KEY (target, app)
) STRICT;

CREATE TABLE IF NOT EXISTS internal_records (
    id         TEXT PRIMARY KEY,
    plugin     TEXT NOT NULL,
    app        TEXT NOT NULL,
    kind       TEXT NOT NULL,
    document   TEXT NOT NULL,
    version    INTEGER NOT NULL,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
) STRICT;

CREATE INDEX IF NOT EXISTS internal_records_scope
    ON internal_records(plugin, app, kind, created_at);

CREATE INDEX IF NOT EXISTS internal_records_walk
    ON internal_records(plugin, app, kind, id);

CREATE TABLE IF NOT EXISTS internal_record_values (
    record TEXT NOT NULL REFERENCES internal_records(id) ON DELETE CASCADE,
    field  TEXT NOT NULL,
    value  TEXT NOT NULL,
    PRIMARY KEY (record, field)
) STRICT;

CREATE INDEX IF NOT EXISTS internal_record_values_lookup
    ON internal_record_values(field, value, record);

CREATE TABLE IF NOT EXISTS snapshots (
    record   TEXT NOT NULL,
    seq      INTEGER NOT NULL,
    kind     TEXT NOT NULL,
    at       INTEGER NOT NULL,
    by       TEXT,
    document TEXT NOT NULL,
    PRIMARY KEY (record, seq)
) STRICT;

CREATE INDEX IF NOT EXISTS snapshots_kind ON snapshots(record, kind, seq);

CREATE TABLE IF NOT EXISTS field_groups (
    scope TEXT NOT NULL,
    owner TEXT NOT NULL,
    definition TEXT NOT NULL,
    PRIMARY KEY (scope, owner)
) STRICT;

CREATE TABLE IF NOT EXISTS sandboxed_plugins (
    name              TEXT PRIMARY KEY,
    version           TEXT NOT NULL,
    hash              TEXT NOT NULL,
    manifest          TEXT NOT NULL,
    enabled            INTEGER NOT NULL,
    granted           TEXT NOT NULL,
    denied            TEXT NOT NULL,
    grants            TEXT NOT NULL,
    next_version      TEXT,
    next_hash         TEXT,
    next_manifest     TEXT,
    previous_version  TEXT,
    previous_hash     TEXT,
    previous_manifest TEXT,
    installed_at      INTEGER NOT NULL,
    updated_at        INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS activity (
    id        INTEGER PRIMARY KEY,
    at        INTEGER NOT NULL,
    actor     TEXT NOT NULL,
    app       TEXT NOT NULL,
    operation TEXT NOT NULL,
    input     TEXT NOT NULL,
    units     TEXT NOT NULL,
    calls     TEXT NOT NULL
) STRICT;

CREATE TRIGGER IF NOT EXISTS activity_kept BEFORE UPDATE ON activity
    BEGIN SELECT RAISE(ABORT, 'the activity log is append-only'); END;

CREATE TRIGGER IF NOT EXISTS activity_never_removed BEFORE DELETE ON activity
    BEGIN SELECT RAISE(ABORT, 'the activity log is append-only'); END;

CREATE TABLE IF NOT EXISTS errors (
    id        INTEGER PRIMARY KEY,
    at        INTEGER NOT NULL,
    actor     TEXT NOT NULL,
    app       TEXT NOT NULL,
    operation TEXT NOT NULL,
    input     TEXT NOT NULL,
    calls     TEXT NOT NULL,
    error     TEXT NOT NULL,
    message   TEXT NOT NULL,
    failed_in TEXT NOT NULL
) STRICT;

CREATE TRIGGER IF NOT EXISTS errors_kept BEFORE UPDATE ON errors
    BEGIN SELECT RAISE(ABORT, 'the error log is append-only'); END;

CREATE TRIGGER IF NOT EXISTS errors_never_removed BEFORE DELETE ON errors
    BEGIN SELECT RAISE(ABORT, 'the error log is append-only'); END;

-- What plugins logged (`ctx.log`): each line with the call it ran in (an operation,
-- `job:<plugin>.<name>`, `event:<name>`) and the activity or error entry it went with, 0
-- for none. Append-only like the two logs.
CREATE TABLE IF NOT EXISTS plugin_log (
    id       INTEGER PRIMARY KEY,
    at       INTEGER NOT NULL,
    plugin   TEXT NOT NULL,
    level    TEXT NOT NULL,
    line     TEXT NOT NULL,
    call     TEXT NOT NULL,
    activity INTEGER NOT NULL,
    error    INTEGER NOT NULL
) STRICT;

CREATE INDEX IF NOT EXISTS plugin_log_by_plugin ON plugin_log (plugin, id);
CREATE INDEX IF NOT EXISTS plugin_log_by_activity ON plugin_log (activity) WHERE activity > 0;
CREATE INDEX IF NOT EXISTS plugin_log_by_error ON plugin_log (error) WHERE error > 0;

CREATE TRIGGER IF NOT EXISTS plugin_log_kept BEFORE UPDATE ON plugin_log
    BEGIN SELECT RAISE(ABORT, 'the plugin log is append-only'); END;

CREATE TRIGGER IF NOT EXISTS plugin_log_never_removed BEFORE DELETE ON plugin_log
    BEGIN SELECT RAISE(ABORT, 'the plugin log is append-only'); END;

-- Jobs a plugin's code queued: written in the caller's transaction, so a rolled-back write
-- queues nothing; run once `due_at` comes, removed when done, kept as failed after the last
-- attempt. A claim (`claimed_until`) lets a run lost to a crash run again.
CREATE TABLE IF NOT EXISTS job_queue (
    id            INTEGER PRIMARY KEY,
    plugin        TEXT NOT NULL,
    name          TEXT NOT NULL,
    input         TEXT NOT NULL,
    due_at        INTEGER NOT NULL,
    attempts      INTEGER NOT NULL DEFAULT 0,
    claimed_until INTEGER NOT NULL DEFAULT 0,
    state         TEXT NOT NULL DEFAULT 'waiting' CHECK (state IN ('waiting', 'failed')),
    problem       TEXT NOT NULL DEFAULT '',
    queued_at     INTEGER NOT NULL,
    language      TEXT NOT NULL DEFAULT '',
    -- When it is cancelled unfinished, retries included; 0 for never.
    timeout_at    INTEGER NOT NULL DEFAULT 0,
    -- The `job_answers` row its result is kept in; empty for a job that returns nothing.
    ticket        TEXT NOT NULL DEFAULT '',
    -- The run of background work a job declared with `.work` reports to; 0 for none yet.
    work          INTEGER NOT NULL DEFAULT 0,
    -- A test run's stubbed outside answers (`job.run --fetched`), JSON; empty for every other.
    fetched       TEXT NOT NULL DEFAULT ''
) STRICT;
CREATE INDEX IF NOT EXISTS job_queue_due ON job_queue (state, due_at);

-- What a job returned (its result), by ticket: one per app, visitor, job and input for a
-- template's `call`, kept a minute past its time so a reload reads it; one per plugin, job and
-- input for code's runs (time 0), kept until the same job and input runs again.
CREATE TABLE IF NOT EXISTS job_answers (
    ticket       TEXT PRIMARY KEY,
    plugin       TEXT NOT NULL,
    name         TEXT NOT NULL,
    state        TEXT NOT NULL CHECK (state IN ('pending', 'answered', 'failed')),
    answer       TEXT NOT NULL DEFAULT '',
    error        TEXT NOT NULL DEFAULT '',
    asked_at     INTEGER NOT NULL,
    timeout_at   INTEGER NOT NULL
) STRICT;

-- What people scheduled for a record: any number, each a transition (`publish` on 5 Nov at
-- 9:00) or, for a live record, its changes published: the fields it changed (`changes`, a JSON
-- object) and what it holds back then, each on a base (`base_id`: another one it builds on,
-- null for what is live). Made by the worker once `due_at` comes, as `scheduled_by` with their
-- rights then; one refused stays `failed`, with why. A `draft` is edits made on top of one
-- (its `base_id`), not scheduled yet.
CREATE TABLE IF NOT EXISTS scheduled_changes (
    id           INTEGER PRIMARY KEY,
    record_id    TEXT NOT NULL REFERENCES records(id) ON DELETE CASCADE,
    transition   TEXT NOT NULL,
    changes      TEXT NOT NULL DEFAULT '',
    held_back    TEXT,
    base_id      INTEGER,
    due_at       INTEGER NOT NULL,
    scheduled_by TEXT NOT NULL,
    scheduled_at INTEGER NOT NULL,
    state        TEXT NOT NULL DEFAULT 'waiting' CHECK (state IN ('waiting', 'failed', 'draft')),
    problem      TEXT NOT NULL DEFAULT ''
) STRICT;
CREATE INDEX IF NOT EXISTS scheduled_changes_due ON scheduled_changes (state, due_at);
CREATE INDEX IF NOT EXISTS scheduled_changes_record ON scheduled_changes (record_id, due_at);

-- What other servers sent to plugins' webhooks (`/_webhooks/<plugin>.<name>`): each delivery,
-- whether its signature held, its body, and how its queued run ended. A verified delivery's
-- own id (`delivery_id`) is kept once: a repeat is dropped.
CREATE TABLE IF NOT EXISTS webhook_deliveries (
    id          INTEGER PRIMARY KEY,
    plugin      TEXT NOT NULL,
    name        TEXT NOT NULL,
    delivery_id TEXT NOT NULL DEFAULT '',
    received_at INTEGER NOT NULL,
    sender      TEXT NOT NULL DEFAULT '',
    verified    INTEGER NOT NULL,
    body        TEXT NOT NULL,
    headers     TEXT NOT NULL DEFAULT '',
    result      TEXT NOT NULL,
    problem     TEXT NOT NULL DEFAULT '',
    lines       TEXT NOT NULL DEFAULT ''
) STRICT;
CREATE INDEX IF NOT EXISTS webhook_deliveries_plugin ON webhook_deliveries (plugin, id);
CREATE INDEX IF NOT EXISTS webhook_deliveries_seen
    ON webhook_deliveries (plugin, name, delivery_id) WHERE delivery_id != '';

-- Background work: each run of work done away from a request (pages rebuilt after a
-- change, a plugin's import), how far it got, and the items that failed.
CREATE TABLE IF NOT EXISTS background_work (
    id          INTEGER PRIMARY KEY,
    label       TEXT NOT NULL,
    cause       TEXT NOT NULL DEFAULT '',
    owner       TEXT NOT NULL DEFAULT '',
    -- Whom its notification is for: the person who started it; empty, the people who manage
    -- its plugin (administrators), or the site's for core's.
    for_person  TEXT NOT NULL DEFAULT '',
    state       TEXT NOT NULL CHECK (state IN ('running', 'done', 'failed', 'stopped')),
    done        INTEGER NOT NULL DEFAULT 0,
    total       INTEGER NOT NULL DEFAULT 0,
    failed      INTEGER NOT NULL DEFAULT 0,
    started_at  INTEGER NOT NULL,
    updated_at  INTEGER NOT NULL,
    finished_at INTEGER NOT NULL DEFAULT 0
) STRICT;
CREATE INDEX IF NOT EXISTS background_work_state ON background_work (state, id);
CREATE TABLE IF NOT EXISTS background_work_failures (
    work   INTEGER NOT NULL REFERENCES background_work(id) ON DELETE CASCADE,
    item   TEXT NOT NULL,
    reason TEXT NOT NULL
) STRICT;
CREATE INDEX IF NOT EXISTS background_work_failures_work ON background_work_failures (work);

-- What a plugin or core tells the people in the admin, under the bell: for a person, a role
-- or everyone (both empty). Read per person: each person's last read is a moment, and what
-- came after it is unread. The newest 1,000 are kept.
CREATE TABLE IF NOT EXISTS notifications (
    id         INTEGER PRIMARY KEY,
    owner      TEXT NOT NULL DEFAULT '',
    title      TEXT NOT NULL,
    text       TEXT NOT NULL DEFAULT '',
    link       TEXT NOT NULL DEFAULT '',
    for_person TEXT NOT NULL DEFAULT '',
    for_role   TEXT NOT NULL DEFAULT '',
    created_at INTEGER NOT NULL
) STRICT;

-- The double-entry ledger: accounts, each one unit for one owner plugin, and the transfers
-- between them, never changed or removed. Totals change in place in the write that moves
-- them; a maker's own id is kept once, so a retry is one indexed read.
CREATE TABLE IF NOT EXISTS ledger_accounts (
    id              TEXT PRIMARY KEY,
    owner           TEXT NOT NULL,
    name            TEXT NOT NULL,
    holder_kind     TEXT NOT NULL DEFAULT '',
    holder          TEXT NOT NULL DEFAULT '',
    key             TEXT NOT NULL DEFAULT '',
    unit            TEXT NOT NULL,
    kind            TEXT NOT NULL,
    limit_kept      TEXT NOT NULL,
    debits_posted   INTEGER NOT NULL DEFAULT 0,
    credits_posted  INTEGER NOT NULL DEFAULT 0,
    debits_pending  INTEGER NOT NULL DEFAULT 0,
    credits_pending INTEGER NOT NULL DEFAULT 0,
    closed          INTEGER NOT NULL DEFAULT 0,
    created_at      INTEGER NOT NULL,
    UNIQUE (owner, name, holder_kind, holder, key, unit)
) STRICT;
CREATE INDEX IF NOT EXISTS ledger_accounts_holder ON ledger_accounts (holder) WHERE holder != '';
CREATE INDEX IF NOT EXISTS ledger_accounts_unit ON ledger_accounts (unit, owner);

CREATE TABLE IF NOT EXISTS ledger_transfers (
    id           TEXT PRIMARY KEY,
    maker        TEXT NOT NULL,
    maker_id     TEXT,
    leg          INTEGER NOT NULL DEFAULT 0,
    made_for     TEXT NOT NULL DEFAULT '',
    action       TEXT NOT NULL,
    debit        TEXT NOT NULL REFERENCES ledger_accounts(id),
    credit       TEXT NOT NULL REFERENCES ledger_accounts(id),
    unit         TEXT NOT NULL,
    amount       INTEGER NOT NULL CHECK (amount > 0),
    reason       TEXT NOT NULL,
    hold         TEXT,
    reverses     TEXT NOT NULL DEFAULT '',
    pair         TEXT NOT NULL DEFAULT '',
    rate         INTEGER NOT NULL DEFAULT 0,
    source       TEXT NOT NULL DEFAULT '',
    chain        TEXT NOT NULL,
    about        TEXT NOT NULL DEFAULT '',
    detail       TEXT NOT NULL DEFAULT '',
    author       TEXT NOT NULL,
    expires_at   INTEGER,
    happened_at  INTEGER NOT NULL,
    posted_at    INTEGER NOT NULL,
    debit_after  INTEGER NOT NULL,
    credit_after INTEGER NOT NULL,
    UNIQUE (maker, maker_id, leg),
    UNIQUE (hold)
) STRICT;
CREATE INDEX IF NOT EXISTS ledger_transfers_debit ON ledger_transfers (debit, id);
CREATE INDEX IF NOT EXISTS ledger_transfers_credit ON ledger_transfers (credit, id);
CREATE INDEX IF NOT EXISTS ledger_transfers_about ON ledger_transfers (about, id) WHERE about != '';
CREATE INDEX IF NOT EXISTS ledger_transfers_detail ON ledger_transfers (detail) WHERE detail != '';
CREATE INDEX IF NOT EXISTS ledger_transfers_reverses
    ON ledger_transfers (reverses) WHERE reverses != '';

-- Merging: every unit state a merge read or made, kept once by hash; how people settled a
-- branch's conflicts, until it is merged; and what its reviewers said, kept in the branch.
CREATE TABLE IF NOT EXISTS merge_states (
    hash  TEXT PRIMARY KEY,
    state TEXT NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS merge_resolutions (
    branch TEXT NOT NULL,
    unit   TEXT NOT NULL,
    part   TEXT NOT NULL,
    take   TEXT NOT NULL,
    chosen TEXT NOT NULL DEFAULT '',
    ours   TEXT NOT NULL,
    theirs TEXT NOT NULL,
    at     INTEGER NOT NULL,
    by     TEXT,
    PRIMARY KEY (branch, unit, part)
) STRICT;

CREATE TABLE IF NOT EXISTS merge_reviews (
    id     INTEGER PRIMARY KEY,
    branch TEXT NOT NULL,
    status TEXT NOT NULL,
    body   TEXT NOT NULL DEFAULT '',
    seq    INTEGER NOT NULL,
    at     INTEGER NOT NULL,
    by     TEXT
) STRICT;

CREATE INDEX IF NOT EXISTS merge_reviews_branch ON merge_reviews (branch, id);

-- Raised by every write to a definition: a process keeping decoded definitions reads them
-- again only when it changed.
CREATE TABLE IF NOT EXISTS schema_generation (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    n  INTEGER NOT NULL
) STRICT;
INSERT OR IGNORE INTO schema_generation (id, n) VALUES (1, 0);
CREATE TRIGGER IF NOT EXISTS schema_generation_content_types_insert
AFTER INSERT ON content_types BEGIN
    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
END;
CREATE TRIGGER IF NOT EXISTS schema_generation_content_types_update
AFTER UPDATE ON content_types BEGIN
    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
END;
CREATE TRIGGER IF NOT EXISTS schema_generation_content_types_delete
AFTER DELETE ON content_types BEGIN
    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
END;
CREATE TRIGGER IF NOT EXISTS schema_generation_field_groups_insert
AFTER INSERT ON field_groups BEGIN
    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
END;
CREATE TRIGGER IF NOT EXISTS schema_generation_field_groups_update
AFTER UPDATE ON field_groups BEGIN
    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
END;
CREATE TRIGGER IF NOT EXISTS schema_generation_field_groups_delete
AFTER DELETE ON field_groups BEGIN
    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
END;
CREATE TRIGGER IF NOT EXISTS schema_generation_taxonomies_insert
AFTER INSERT ON taxonomies BEGIN
    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
END;
CREATE TRIGGER IF NOT EXISTS schema_generation_taxonomies_update
AFTER UPDATE ON taxonomies BEGIN
    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
END;
CREATE TRIGGER IF NOT EXISTS schema_generation_taxonomies_delete
AFTER DELETE ON taxonomies BEGIN
    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
END;
CREATE TRIGGER IF NOT EXISTS schema_generation_settings_insert
AFTER INSERT ON settings BEGIN
    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
END;
CREATE TRIGGER IF NOT EXISTS schema_generation_settings_update
AFTER UPDATE ON settings BEGIN
    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
END;
CREATE TRIGGER IF NOT EXISTS schema_generation_settings_delete
AFTER DELETE ON settings BEGIN
    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
END;
CREATE TRIGGER IF NOT EXISTS schema_generation_sandboxed_plugins_insert
AFTER INSERT ON sandboxed_plugins BEGIN
    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
END;
CREATE TRIGGER IF NOT EXISTS schema_generation_sandboxed_plugins_update
AFTER UPDATE ON sandboxed_plugins BEGIN
    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
END;
CREATE TRIGGER IF NOT EXISTS schema_generation_sandboxed_plugins_delete
AFTER DELETE ON sandboxed_plugins BEGIN
    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
END;

-- Each entry's units as rows, filled as it is written: a filter by unit reads an index,
-- never every entry's list.
CREATE TABLE IF NOT EXISTS activity_units (
    unit     TEXT NOT NULL,
    activity INTEGER NOT NULL REFERENCES activity(id),
    PRIMARY KEY (unit, activity)
) STRICT, WITHOUT ROWID;
CREATE TRIGGER IF NOT EXISTS activity_units_kept AFTER INSERT ON activity BEGIN
    INSERT OR IGNORE INTO activity_units (unit, activity)
        SELECT value, NEW.id FROM json_each(NEW.units) WHERE json_valid(NEW.units);
END;
