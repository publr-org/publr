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

-- Accounts in the order a page lists them, and how many each type of user has; the accounts
-- of no type, who are staff, in a table of their own: found without going through every
-- customer. Kept by triggers.
CREATE INDEX IF NOT EXISTS users_created ON users(created_at, email);
CREATE TABLE IF NOT EXISTS user_type_counts (
    user_type TEXT PRIMARY KEY,
    n         INTEGER NOT NULL
) STRICT, WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS users_of_no_type (
    user_id TEXT PRIMARY KEY
) STRICT, WITHOUT ROWID;
CREATE TRIGGER IF NOT EXISTS users_of_no_type_made AFTER INSERT ON users BEGIN
    INSERT INTO users_of_no_type (user_id) VALUES (NEW.id) ON CONFLICT (user_id) DO NOTHING;
END;
CREATE TRIGGER IF NOT EXISTS users_of_no_type_gone AFTER DELETE ON users BEGIN
    DELETE FROM users_of_no_type WHERE user_id = OLD.id;
END;
CREATE TRIGGER IF NOT EXISTS user_types_made AFTER INSERT ON user_types BEGIN
    INSERT INTO user_type_counts (user_type, n) VALUES (NEW.user_type, 1)
        ON CONFLICT (user_type) DO UPDATE SET n = n + 1;
    DELETE FROM users_of_no_type WHERE user_id = NEW.user_id;
END;
CREATE TRIGGER IF NOT EXISTS user_types_gone AFTER DELETE ON user_types BEGIN
    UPDATE user_type_counts SET n = n - 1 WHERE user_type = OLD.user_type;
    INSERT INTO users_of_no_type (user_id) SELECT id FROM users WHERE id = OLD.user_id
        AND NOT EXISTS (SELECT 1 FROM user_types WHERE user_id = OLD.user_id)
        ON CONFLICT (user_id) DO NOTHING;
END;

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

-- A type's records in one status, as last saved or as made: what a list walks.
CREATE INDEX IF NOT EXISTS records_list ON records(type_id, status, updated_at, id);
CREATE INDEX IF NOT EXISTS records_made ON records(type_id, status, created_at, id);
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
-- Who the records of each type name in rows of their own, and how many rows name each:
-- whether any has its own, and who they are, without reading them. Kept by triggers.
CREATE TABLE IF NOT EXISTS access_by_type (
    type_id TEXT NOT NULL,
    who     TEXT NOT NULL,
    n       INTEGER NOT NULL,
    PRIMARY KEY (type_id, who)
) STRICT, WITHOUT ROWID;
CREATE TRIGGER IF NOT EXISTS access_by_type_made AFTER INSERT ON access BEGIN
    INSERT INTO access_by_type (type_id, who, n)
        SELECT type_id, NEW.who, 1 FROM records WHERE id = NEW.target
        ON CONFLICT (type_id, who) DO UPDATE SET n = n + 1;
END;
CREATE TRIGGER IF NOT EXISTS access_by_type_gone AFTER DELETE ON access BEGIN
    UPDATE access_by_type SET n = n - 1 WHERE who = OLD.who
        AND type_id = (SELECT type_id FROM records WHERE id = OLD.target);
    DELETE FROM access_by_type WHERE who = OLD.who AND n = 0
        AND type_id = (SELECT type_id FROM records WHERE id = OLD.target);
END;
CREATE TRIGGER IF NOT EXISTS access_by_type_moved AFTER UPDATE OF target, who ON access
WHEN OLD.target <> NEW.target OR OLD.who <> NEW.who BEGIN
    UPDATE access_by_type SET n = n - 1 WHERE who = OLD.who
        AND type_id = (SELECT type_id FROM records WHERE id = OLD.target);
    DELETE FROM access_by_type WHERE who = OLD.who AND n = 0
        AND type_id = (SELECT type_id FROM records WHERE id = OLD.target);
    INSERT INTO access_by_type (type_id, who, n)
        SELECT type_id, NEW.who, 1 FROM records WHERE id = NEW.target
        ON CONFLICT (type_id, who) DO UPDATE SET n = n + 1;
END;
-- A record's rows go first, while it is still there to say its type.
CREATE TRIGGER IF NOT EXISTS access_by_type_record_gone BEFORE DELETE ON records BEGIN
    DELETE FROM access WHERE target = OLD.id;
END;
CREATE TRIGGER IF NOT EXISTS access_by_type_retyped BEFORE UPDATE OF type_id ON records
WHEN OLD.type_id <> NEW.type_id BEGIN
    UPDATE access_by_type SET n = n - (SELECT count(*) FROM access a
        WHERE a.target = OLD.id AND a.who = access_by_type.who) WHERE type_id = OLD.type_id;
    DELETE FROM access_by_type WHERE type_id = OLD.type_id AND n = 0;
    INSERT INTO access_by_type (type_id, who, n)
        SELECT NEW.type_id, who, 1 FROM access WHERE target = OLD.id
        ON CONFLICT (type_id, who) DO UPDATE SET n = n + 1;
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
-- The records without a live value in a field some record of their type has had one in: a
-- list in a field's order reads the ones without it here, however few they are among the
-- rest. Kept by the same triggers.
CREATE TABLE IF NOT EXISTS record_empties (
    type_id TEXT NOT NULL,
    field   TEXT NOT NULL,
    status  TEXT NOT NULL,
    record  TEXT NOT NULL,
    PRIMARY KEY (type_id, field, status, record)
) STRICT, WITHOUT ROWID;
CREATE TRIGGER IF NOT EXISTS record_counts_record_made AFTER INSERT ON records BEGIN
    INSERT INTO record_counts (type_id, field, n) VALUES (NEW.type_id, '', 1)
        ON CONFLICT (type_id, field) DO UPDATE SET n = n + 1;
    INSERT INTO record_empties (type_id, field, status, record)
        SELECT NEW.type_id, field, NEW.status, NEW.id FROM record_counts
        WHERE type_id = NEW.type_id AND field <> '' AND field NOT GLOB '*[@~]*';
END;
CREATE TRIGGER IF NOT EXISTS record_counts_record_gone AFTER DELETE ON records BEGIN
    UPDATE record_counts SET n = n - 1 WHERE type_id = OLD.type_id AND field = '';
    DELETE FROM record_empties WHERE type_id = OLD.type_id AND status = OLD.status
        AND record = OLD.id
        AND field IN (SELECT field FROM record_counts WHERE type_id = OLD.type_id);
END;
CREATE TRIGGER IF NOT EXISTS record_counts_record_moved
AFTER UPDATE OF status ON records
WHEN OLD.type_id = NEW.type_id AND OLD.status <> NEW.status BEGIN
    UPDATE record_empties SET status = NEW.status WHERE type_id = OLD.type_id
        AND status = OLD.status AND record = OLD.id
        AND field IN (SELECT field FROM record_counts WHERE type_id = OLD.type_id);
END;
CREATE TRIGGER IF NOT EXISTS record_counts_record_retyped
AFTER UPDATE OF type_id ON records WHEN OLD.type_id <> NEW.type_id BEGIN
    UPDATE record_counts SET n = n - 1 WHERE type_id = OLD.type_id AND field = '';
    INSERT INTO record_counts (type_id, field, n) VALUES (NEW.type_id, '', 1)
        ON CONFLICT (type_id, field) DO UPDATE SET n = n + 1;
    DELETE FROM record_empties WHERE type_id = OLD.type_id AND status = OLD.status
        AND record = OLD.id
        AND field IN (SELECT field FROM record_counts WHERE type_id = OLD.type_id);
    INSERT INTO record_empties (type_id, field, status, record)
        SELECT NEW.type_id, c.field, NEW.status, NEW.id FROM record_counts c
        WHERE c.type_id = NEW.type_id AND c.field <> '' AND c.field NOT GLOB '*[@~]*'
        AND NOT EXISTS (SELECT 1 FROM record_values v WHERE v.record = NEW.id
            AND v.slot = 'live' AND v.field = c.field AND v.ordinal = 0
            AND v.type_id = NEW.type_id AND v.kind NOT IN ('ref', 'long'));
END;
CREATE TRIGGER IF NOT EXISTS record_counts_value_made AFTER INSERT ON record_values
WHEN NEW.slot = 'live' AND NEW.ordinal = 0 AND NEW.kind NOT IN ('ref', 'long')
    AND instr(NEW.field, '.') = 0 BEGIN
    -- The field's first value: every record of the type is without it until now.
    INSERT INTO record_empties (type_id, field, status, record)
        SELECT r.type_id, NEW.field, r.status, r.id FROM (SELECT NEW.type_id AS first
            WHERE NEW.field NOT GLOB '*[.@~]*' AND NOT EXISTS (SELECT 1 FROM record_counts
                WHERE type_id = NEW.type_id AND field = NEW.field)) f
        CROSS JOIN records r ON r.type_id = f.first;
    INSERT INTO record_counts (type_id, field, n) VALUES (NEW.type_id, NEW.field, 1)
        ON CONFLICT (type_id, field) DO UPDATE SET n = n + 1;
    DELETE FROM record_empties WHERE type_id = NEW.type_id AND field = NEW.field
        AND status = (SELECT status FROM records WHERE id = NEW.record)
        AND record = NEW.record;
END;
CREATE TRIGGER IF NOT EXISTS record_counts_value_gone AFTER DELETE ON record_values
WHEN OLD.slot = 'live' AND OLD.ordinal = 0 AND OLD.kind NOT IN ('ref', 'long')
    AND instr(OLD.field, '.') = 0 BEGIN
    UPDATE record_counts SET n = n - 1 WHERE type_id = OLD.type_id AND field = OLD.field;
    INSERT INTO record_empties (type_id, field, status, record)
        SELECT type_id, OLD.field, status, id FROM records
        WHERE id = OLD.record AND +type_id = OLD.type_id AND OLD.field NOT GLOB '*[@~]*'
        AND EXISTS (SELECT 1 FROM record_counts
            WHERE type_id = OLD.type_id AND field = OLD.field);
END;
CREATE TRIGGER IF NOT EXISTS record_counts_value_moved AFTER UPDATE ON record_values
WHEN (OLD.slot = 'live' AND OLD.ordinal = 0)
    OR (NEW.slot = 'live' AND NEW.ordinal = 0) BEGIN
    UPDATE record_counts SET n = n - 1 WHERE OLD.slot = 'live' AND OLD.ordinal = 0
        AND OLD.kind NOT IN ('ref', 'long') AND instr(OLD.field, '.') = 0
        AND type_id = OLD.type_id AND field = OLD.field;
    INSERT INTO record_empties (type_id, field, status, record)
        SELECT type_id, OLD.field, status, id FROM records
        WHERE id = OLD.record AND +type_id = OLD.type_id AND OLD.slot = 'live'
        AND OLD.ordinal = 0 AND OLD.kind NOT IN ('ref', 'long')
        AND OLD.field NOT GLOB '*[.@~]*';
    INSERT INTO record_empties (type_id, field, status, record)
        SELECT r.type_id, NEW.field, r.status, r.id FROM (SELECT NEW.type_id AS first
            WHERE NEW.field NOT GLOB '*[.@~]*' AND NEW.slot = 'live' AND NEW.ordinal = 0
            AND NEW.kind NOT IN ('ref', 'long')
            AND NOT EXISTS (SELECT 1 FROM record_counts
                WHERE type_id = NEW.type_id AND field = NEW.field)) f
        CROSS JOIN records r ON r.type_id = f.first;
    INSERT INTO record_counts (type_id, field, n)
        SELECT NEW.type_id, NEW.field, 1 WHERE NEW.slot = 'live' AND NEW.ordinal = 0
        AND NEW.kind NOT IN ('ref', 'long') AND instr(NEW.field, '.') = 0
        ON CONFLICT (type_id, field) DO UPDATE SET n = n + 1;
    DELETE FROM record_empties WHERE NEW.slot = 'live' AND NEW.ordinal = 0
        AND NEW.kind NOT IN ('ref', 'long')
        AND type_id = NEW.type_id AND field = NEW.field
        AND status = (SELECT status FROM records WHERE id = NEW.record)
        AND record = NEW.record;
END;

-- How many records each type has in each status: how many a list holds, and which ones a
-- list has any in, without reading them. Kept by triggers on every write.
CREATE TABLE IF NOT EXISTS record_statuses (
    type_id TEXT NOT NULL,
    status  TEXT NOT NULL,
    n       INTEGER NOT NULL,
    PRIMARY KEY (type_id, status)
) STRICT, WITHOUT ROWID;
CREATE TRIGGER IF NOT EXISTS record_statuses_made AFTER INSERT ON records BEGIN
    INSERT INTO record_statuses (type_id, status, n) VALUES (NEW.type_id, NEW.status, 1)
        ON CONFLICT (type_id, status) DO UPDATE SET n = n + 1;
END;
CREATE TRIGGER IF NOT EXISTS record_statuses_gone AFTER DELETE ON records BEGIN
    UPDATE record_statuses SET n = n - 1 WHERE type_id = OLD.type_id AND status = OLD.status;
END;
CREATE TRIGGER IF NOT EXISTS record_statuses_moved AFTER UPDATE OF type_id, status ON records
WHEN OLD.type_id <> NEW.type_id OR OLD.status <> NEW.status BEGIN
    UPDATE record_statuses SET n = n - 1 WHERE type_id = OLD.type_id AND status = OLD.status;
    INSERT INTO record_statuses (type_id, status, n) VALUES (NEW.type_id, NEW.status, 1)
        ON CONFLICT (type_id, status) DO UPDATE SET n = n + 1;
END;

-- The searchable text of records, one row per value, found by its owner; the full-text index
-- over it, `record_search_index`, is kept by the triggers. Replacing one owner's text costs the same
-- however much text the site holds.
CREATE TABLE IF NOT EXISTS record_search (
    id      INTEGER PRIMARY KEY AUTOINCREMENT,
    record  TEXT NOT NULL,
    slot    TEXT NOT NULL,
    type_id TEXT NOT NULL,
    field   TEXT NOT NULL,
    text    TEXT NOT NULL
) STRICT;

CREATE INDEX IF NOT EXISTS record_search_record ON record_search(record, slot);

CREATE VIRTUAL TABLE IF NOT EXISTS record_search_index USING fts5(
    text,
    content='record_search',
    content_rowid='id'
);

CREATE TRIGGER IF NOT EXISTS record_search_made AFTER INSERT ON record_search BEGIN
    INSERT INTO record_search_index (rowid, text) VALUES (NEW.id, NEW.text);
END;
CREATE TRIGGER IF NOT EXISTS record_search_gone AFTER DELETE ON record_search BEGIN
    INSERT INTO record_search_index (record_search_index, rowid, text)
        VALUES ('delete', OLD.id, OLD.text);
END;
CREATE TRIGGER IF NOT EXISTS record_search_changed AFTER UPDATE OF id, text ON record_search BEGIN
    INSERT INTO record_search_index (record_search_index, rowid, text)
        VALUES ('delete', OLD.id, OLD.text);
    INSERT INTO record_search_index (rowid, text) VALUES (NEW.id, NEW.text);
END;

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

-- The searchable text of terms, one row per value, found by its owner; the full-text index
-- over it, `term_search_index`, is kept by the triggers. Replacing one owner's text costs the same
-- however much text the site holds.
CREATE TABLE IF NOT EXISTS term_search (
    id      INTEGER PRIMARY KEY AUTOINCREMENT,
    record  TEXT NOT NULL,
    slot    TEXT NOT NULL,
    type_id TEXT NOT NULL,
    field   TEXT NOT NULL,
    text    TEXT NOT NULL
) STRICT;

CREATE INDEX IF NOT EXISTS term_search_record ON term_search(record, slot);

CREATE VIRTUAL TABLE IF NOT EXISTS term_search_index USING fts5(
    text,
    content='term_search',
    content_rowid='id'
);

CREATE TRIGGER IF NOT EXISTS term_search_made AFTER INSERT ON term_search BEGIN
    INSERT INTO term_search_index (rowid, text) VALUES (NEW.id, NEW.text);
END;
CREATE TRIGGER IF NOT EXISTS term_search_gone AFTER DELETE ON term_search BEGIN
    INSERT INTO term_search_index (term_search_index, rowid, text)
        VALUES ('delete', OLD.id, OLD.text);
END;
CREATE TRIGGER IF NOT EXISTS term_search_changed AFTER UPDATE OF id, text ON term_search BEGIN
    INSERT INTO term_search_index (term_search_index, rowid, text)
        VALUES ('delete', OLD.id, OLD.text);
    INSERT INTO term_search_index (rowid, text) VALUES (NEW.id, NEW.text);
END;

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

-- The searchable text of accounts, one row per value, found by its owner; the full-text index
-- over it, `user_search_index`, is kept by the triggers. Replacing one owner's text costs the same
-- however much text the site holds.
CREATE TABLE IF NOT EXISTS user_search (
    id      INTEGER PRIMARY KEY AUTOINCREMENT,
    record  TEXT NOT NULL,
    slot    TEXT NOT NULL,
    type_id TEXT NOT NULL,
    field   TEXT NOT NULL,
    text    TEXT NOT NULL
) STRICT;

CREATE INDEX IF NOT EXISTS user_search_record ON user_search(record, slot);

CREATE VIRTUAL TABLE IF NOT EXISTS user_search_index USING fts5(
    text,
    content='user_search',
    content_rowid='id'
);

CREATE TRIGGER IF NOT EXISTS user_search_made AFTER INSERT ON user_search BEGIN
    INSERT INTO user_search_index (rowid, text) VALUES (NEW.id, NEW.text);
END;
CREATE TRIGGER IF NOT EXISTS user_search_gone AFTER DELETE ON user_search BEGIN
    INSERT INTO user_search_index (user_search_index, rowid, text)
        VALUES ('delete', OLD.id, OLD.text);
END;
CREATE TRIGGER IF NOT EXISTS user_search_changed AFTER UPDATE OF id, text ON user_search BEGIN
    INSERT INTO user_search_index (user_search_index, rowid, text)
        VALUES ('delete', OLD.id, OLD.text);
    INSERT INTO user_search_index (rowid, text) VALUES (NEW.id, NEW.text);
END;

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
CREATE INDEX IF NOT EXISTS media_large ON media(size, record) WHERE size >= 10485760;

-- What the media library counts each file under: all files, the month it was made in, no
-- folder, not looked at yet, each folder and tag. A file's rows are worked out again by
-- `media_facets_again`, whatever about it changed; every other trigger only touches it.
CREATE TABLE IF NOT EXISTS media_facets (
    record  TEXT NOT NULL,
    part    TEXT NOT NULL,
    value   TEXT NOT NULL,
    type_id TEXT NOT NULL,
    private INTEGER NOT NULL,
    PRIMARY KEY (record, part, value)
) STRICT, WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS media_counts (
    type_id TEXT NOT NULL,
    part    TEXT NOT NULL,
    value   TEXT NOT NULL,
    private INTEGER NOT NULL,
    n       INTEGER NOT NULL,
    PRIMARY KEY (type_id, part, value, private)
) STRICT, WITHOUT ROWID;
CREATE TRIGGER IF NOT EXISTS media_counts_made AFTER INSERT ON media_facets BEGIN
    INSERT INTO media_counts (type_id, part, value, private, n)
        VALUES (NEW.type_id, NEW.part, NEW.value, NEW.private, 1)
        ON CONFLICT (type_id, part, value, private) DO UPDATE SET n = n + 1;
END;
CREATE TRIGGER IF NOT EXISTS media_counts_gone AFTER DELETE ON media_facets BEGIN
    UPDATE media_counts SET n = n - 1 WHERE type_id = OLD.type_id AND part = OLD.part
        AND value = OLD.value AND private = OLD.private;
    DELETE FROM media_counts WHERE type_id = OLD.type_id AND part = OLD.part
        AND value = OLD.value AND private = OLD.private AND n = 0;
END;
CREATE TRIGGER IF NOT EXISTS media_facets_again
AFTER UPDATE OF record, created_at, unreviewed, private ON media BEGIN
    DELETE FROM media_facets WHERE record = NEW.record;
    INSERT INTO media_facets (record, part, value, type_id, private)
        SELECT r.id, f.part, f.value, r.type_id, NEW.private FROM records r JOIN (
            SELECT 'all' AS part, '' AS value
            UNION ALL SELECT 'month', strftime('%Y-%m', NEW.created_at / 1000, 'unixepoch')
            UNION ALL SELECT 'unreviewed', '' WHERE NEW.unreviewed = 1
            UNION ALL SELECT 'unsorted', '' WHERE NOT EXISTS (SELECT 1 FROM record_terms
                WHERE record = NEW.record AND slot = 'live' AND field = 'media_folders')
            UNION ALL SELECT field, term FROM record_terms WHERE record = NEW.record
                AND slot = 'live' AND field IN ('media_folders', 'media_tags')
        ) f WHERE r.id = NEW.record AND r.status <> 'trashed';
END;
CREATE TRIGGER IF NOT EXISTS media_facets_made AFTER INSERT ON media BEGIN
    UPDATE media SET record = record WHERE record = NEW.record;
END;
CREATE TRIGGER IF NOT EXISTS media_facets_gone AFTER DELETE ON media BEGIN
    DELETE FROM media_facets WHERE record = OLD.record;
END;
CREATE TRIGGER IF NOT EXISTS media_facets_record_moved
AFTER UPDATE OF status, type_id ON records
WHEN (OLD.status = 'trashed') <> (NEW.status = 'trashed') OR OLD.type_id <> NEW.type_id BEGIN
    UPDATE media SET record = record WHERE record = NEW.id;
END;
CREATE TRIGGER IF NOT EXISTS media_facets_filed AFTER INSERT ON record_terms
WHEN NEW.slot = 'live' AND NEW.field IN ('media_folders', 'media_tags') BEGIN
    UPDATE media SET record = record WHERE record = NEW.record;
END;
CREATE TRIGGER IF NOT EXISTS media_facets_unfiled AFTER DELETE ON record_terms
WHEN OLD.slot = 'live' AND OLD.field IN ('media_folders', 'media_tags') BEGIN
    UPDATE media SET record = record WHERE record = OLD.record;
END;
CREATE TRIGGER IF NOT EXISTS media_facets_refiled AFTER UPDATE ON record_terms
WHEN (OLD.slot = 'live' OR NEW.slot = 'live')
    AND NEW.field IN ('media_folders', 'media_tags') BEGIN
    UPDATE media SET record = record WHERE record IN (OLD.record, NEW.record);
END;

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

-- How many records of each type point at each target (a record, term or person), live or
-- pending, those in the trash left out: whether a target is broken, and for how many, is
-- known without reading who points at it. Kept by triggers on every write.
CREATE TABLE IF NOT EXISTS record_pointers (
    target  TEXT NOT NULL,
    type_id TEXT NOT NULL,
    holders INTEGER NOT NULL,
    PRIMARY KEY (target, type_id)
) STRICT, WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS record_pointers_type ON record_pointers(type_id);

-- The types whose records may not point at another type's: it is not shared with their app
-- (`app`, '' for a Global type). Kept by triggers when a definition's sharing changes.
CREATE TABLE IF NOT EXISTS type_unshared (
    holder TEXT NOT NULL,
    target TEXT NOT NULL,
    app    TEXT NOT NULL,
    PRIMARY KEY (holder, target)
) STRICT, WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS type_unshared_target ON type_unshared(target, app);

-- Health's broken references, one row per target and, when its type is not shared, per app
-- whose records point at it; `kept` when someone left it as it is and nothing changed since.
-- Worked out again for one target by `health_cases_again`, whatever about it changed.
CREATE TABLE IF NOT EXISTS health_cases (
    target  TEXT NOT NULL,
    app     TEXT NOT NULL,
    reason  TEXT NOT NULL,
    holders INTEGER NOT NULL,
    kept    INTEGER NOT NULL,
    PRIMARY KEY (target, app)
) STRICT, WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS health_cases_open ON health_cases(target, app) WHERE kept = 0;

-- How many cases are open (kept 0) and kept (kept 1).
CREATE TABLE IF NOT EXISTS health_totals (
    kept INTEGER PRIMARY KEY CHECK (kept IN (0, 1)),
    n    INTEGER NOT NULL
) STRICT;
INSERT OR IGNORE INTO health_totals (kept, n) VALUES (0, 0), (1, 0);
CREATE TRIGGER IF NOT EXISTS health_totals_made AFTER INSERT ON health_cases BEGIN
    UPDATE health_totals SET n = n + 1 WHERE kept = NEW.kept;
END;
CREATE TRIGGER IF NOT EXISTS health_totals_gone AFTER DELETE ON health_cases BEGIN
    UPDATE health_totals SET n = n - 1 WHERE kept = OLD.kept;
END;

-- The one place that decides what is broken. Every other trigger only touches the target's
-- rows in `record_pointers`.
CREATE TRIGGER IF NOT EXISTS health_cases_again AFTER UPDATE ON record_pointers BEGIN
    DELETE FROM health_cases WHERE target = NEW.target;
    INSERT INTO health_cases (target, app, reason, holders, kept)
        SELECT NEW.target, found.app, found.reason, found.holders, kept.target IS NOT NULL
        FROM (
            SELECT CASE WHEN r.status <> 'trashed' THEN u.app ELSE '' END AS app,
                min(CASE WHEN r.id IS NULL AND m.id IS NULL THEN 'gone'
                    WHEN coalesce(r.status, m.status) = 'trashed' THEN 'deleted'
                    ELSE 'not_shared' END) AS reason,
                sum(p.holders) AS holders
            FROM record_pointers p
            LEFT JOIN records r ON r.id = p.target
            LEFT JOIN terms m ON m.id = p.target
            LEFT JOIN type_unshared u ON u.holder = p.type_id AND u.target = r.type_id
            WHERE p.target = NEW.target AND p.holders > 0
                AND (m.id IS NULL OR m.status = 'trashed')
                AND (r.id IS NULL OR r.status = 'trashed' OR u.holder IS NOT NULL)
                AND NOT EXISTS (SELECT 1 FROM users WHERE id = NEW.target)
            GROUP BY 1
        ) AS found
        LEFT JOIN health_kept kept ON kept.target = NEW.target AND kept.app = found.app
            AND kept.reason = found.reason AND kept.holders = found.holders;
END;

-- A record counts once for a target, however many of its fields and slots point at it.
CREATE TRIGGER IF NOT EXISTS record_pointers_value_made AFTER INSERT ON record_values
WHEN NEW.kind = 'ref' AND NEW.slot IN ('live', 'pending')
    AND NOT EXISTS (SELECT 1 FROM records WHERE id = NEW.record AND status = 'trashed')
    AND NOT EXISTS (SELECT 1 FROM record_values WHERE value = NEW.value
        AND record = NEW.record AND kind = 'ref' AND slot IN ('live', 'pending')
        AND type_id = NEW.type_id AND rowid <> NEW.rowid) BEGIN
    INSERT INTO record_pointers (target, type_id, holders) VALUES (NEW.value, NEW.type_id, 0)
        ON CONFLICT (target, type_id) DO NOTHING;
    UPDATE record_pointers SET holders = holders + 1
        WHERE target = NEW.value AND type_id = NEW.type_id;
END;
CREATE TRIGGER IF NOT EXISTS record_pointers_value_gone AFTER DELETE ON record_values
WHEN OLD.kind = 'ref' AND OLD.slot IN ('live', 'pending')
    AND NOT EXISTS (SELECT 1 FROM records WHERE id = OLD.record AND status = 'trashed')
    AND NOT EXISTS (SELECT 1 FROM record_values WHERE value = OLD.value
        AND record = OLD.record AND kind = 'ref' AND slot IN ('live', 'pending')
        AND type_id = OLD.type_id) BEGIN
    UPDATE record_pointers SET holders = holders - 1
        WHERE target = OLD.value AND type_id = OLD.type_id;
    DELETE FROM record_pointers
        WHERE target = OLD.value AND type_id = OLD.type_id AND holders = 0;
END;
-- A value changed in place, or moved to or from a slot that counts (never pending to live,
-- which every publish does).
CREATE TRIGGER IF NOT EXISTS record_pointers_value_left AFTER UPDATE ON record_values
WHEN OLD.kind = 'ref' AND OLD.slot IN ('live', 'pending')
    AND NOT EXISTS (SELECT 1 FROM records WHERE id = OLD.record AND status = 'trashed')
    AND NOT EXISTS (SELECT 1 FROM record_values WHERE value = OLD.value
        AND record = OLD.record AND kind = 'ref' AND slot IN ('live', 'pending')
        AND type_id = OLD.type_id) BEGIN
    UPDATE record_pointers SET holders = holders - 1
        WHERE target = OLD.value AND type_id = OLD.type_id;
    DELETE FROM record_pointers
        WHERE target = OLD.value AND type_id = OLD.type_id AND holders = 0;
END;
CREATE TRIGGER IF NOT EXISTS record_pointers_value_came AFTER UPDATE ON record_values
WHEN NEW.kind = 'ref' AND NEW.slot IN ('live', 'pending')
    AND NOT (OLD.kind = 'ref' AND OLD.slot IN ('live', 'pending') AND OLD.value = NEW.value
        AND OLD.record = NEW.record AND OLD.type_id = NEW.type_id)
    AND NOT EXISTS (SELECT 1 FROM records WHERE id = NEW.record AND status = 'trashed')
    AND NOT EXISTS (SELECT 1 FROM record_values WHERE value = NEW.value
        AND record = NEW.record AND kind = 'ref' AND slot IN ('live', 'pending')
        AND type_id = NEW.type_id AND rowid <> NEW.rowid) BEGIN
    INSERT INTO record_pointers (target, type_id, holders) VALUES (NEW.value, NEW.type_id, 0)
        ON CONFLICT (target, type_id) DO NOTHING;
    UPDATE record_pointers SET holders = holders + 1
        WHERE target = NEW.value AND type_id = NEW.type_id;
END;

-- A record into the trash takes its pointers out of the counts, out of it puts them back;
-- one deleted lets go of them while it is still there to say it was in the trash.
CREATE TRIGGER IF NOT EXISTS record_pointers_holder_trashed AFTER UPDATE OF status ON records
WHEN NEW.status = 'trashed' AND OLD.status <> 'trashed' BEGIN
    UPDATE record_pointers SET holders = holders - 1 WHERE (target, type_id) IN (
        SELECT value, type_id FROM record_values
        WHERE record = NEW.id AND kind = 'ref' AND slot IN ('live', 'pending'));
    DELETE FROM record_pointers WHERE holders = 0 AND (target, type_id) IN (
        SELECT value, type_id FROM record_values
        WHERE record = NEW.id AND kind = 'ref' AND slot IN ('live', 'pending'));
END;
CREATE TRIGGER IF NOT EXISTS record_pointers_holder_restored AFTER UPDATE OF status ON records
WHEN NEW.status <> 'trashed' AND OLD.status = 'trashed' BEGIN
    INSERT INTO record_pointers (target, type_id, holders)
        SELECT DISTINCT value, type_id, 0 FROM record_values
        WHERE record = NEW.id AND kind = 'ref' AND slot IN ('live', 'pending')
        ON CONFLICT (target, type_id) DO NOTHING;
    UPDATE record_pointers SET holders = holders + 1 WHERE (target, type_id) IN (
        SELECT value, type_id FROM record_values
        WHERE record = NEW.id AND kind = 'ref' AND slot IN ('live', 'pending'));
END;
CREATE TRIGGER IF NOT EXISTS record_pointers_holder_gone BEFORE DELETE ON records BEGIN
    DELETE FROM record_values WHERE record = OLD.id AND kind = 'ref';
END;

-- What a target is changed: its cases are worked out again.
CREATE TRIGGER IF NOT EXISTS health_record_made AFTER INSERT ON records BEGIN
    UPDATE record_pointers SET holders = holders WHERE target = NEW.id;
END;
CREATE TRIGGER IF NOT EXISTS health_record_gone AFTER DELETE ON records BEGIN
    UPDATE record_pointers SET holders = holders WHERE target = OLD.id;
END;
CREATE TRIGGER IF NOT EXISTS health_record_changed
AFTER UPDATE OF id, type_id, status ON records
WHEN OLD.id <> NEW.id OR OLD.type_id <> NEW.type_id
    OR (OLD.status = 'trashed') <> (NEW.status = 'trashed') BEGIN
    UPDATE record_pointers SET holders = holders WHERE target IN (OLD.id, NEW.id);
END;
CREATE TRIGGER IF NOT EXISTS health_term_made AFTER INSERT ON terms BEGIN
    UPDATE record_pointers SET holders = holders WHERE target = NEW.id;
END;
CREATE TRIGGER IF NOT EXISTS health_term_gone AFTER DELETE ON terms BEGIN
    UPDATE record_pointers SET holders = holders WHERE target = OLD.id;
END;
CREATE TRIGGER IF NOT EXISTS health_term_changed AFTER UPDATE OF id, status ON terms
WHEN OLD.id <> NEW.id OR (OLD.status = 'trashed') <> (NEW.status = 'trashed') BEGIN
    UPDATE record_pointers SET holders = holders WHERE target IN (OLD.id, NEW.id);
END;
CREATE TRIGGER IF NOT EXISTS health_user_made AFTER INSERT ON users BEGIN
    UPDATE record_pointers SET holders = holders WHERE target = NEW.id;
END;
CREATE TRIGGER IF NOT EXISTS health_user_gone AFTER DELETE ON users BEGIN
    UPDATE record_pointers SET holders = holders WHERE target = OLD.id;
END;
CREATE TRIGGER IF NOT EXISTS health_kept_made AFTER INSERT ON health_kept BEGIN
    UPDATE record_pointers SET holders = holders WHERE target = NEW.target;
END;
CREATE TRIGGER IF NOT EXISTS health_kept_changed AFTER UPDATE ON health_kept BEGIN
    UPDATE record_pointers SET holders = holders WHERE target IN (OLD.target, NEW.target);
END;
CREATE TRIGGER IF NOT EXISTS health_kept_gone AFTER DELETE ON health_kept BEGIN
    UPDATE record_pointers SET holders = holders WHERE target = OLD.target;
END;

-- Where a type lives or who it is shared with changed: the types apart from it are worked
-- out again, and the cases of the records it is about. Media is open to every app.
CREATE TRIGGER IF NOT EXISTS type_unshared_made AFTER INSERT ON content_types BEGIN
    INSERT INTO type_unshared (holder, target, app)
        SELECT h.id, t.id, coalesce(h.definition ->> '$.app', '')
        FROM content_types h JOIN content_types t
        WHERE NEW.id IN (h.id, t.id) AND t.definition ->> '$.kind' IS NOT 'media'
            AND NOT CASE WHEN coalesce(h.definition ->> '$.app', '') = ''
                THEN coalesce(t.definition ->> '$.app', '') = ''
                ELSE coalesce(t.definition ->> '$.app', '') = h.definition ->> '$.app'
                    OR coalesce(t.definition ->> '$.shared.all',
                        t.definition ->> '$.shared' IS NULL
                            AND coalesce(t.definition ->> '$.app', '') = '')
                    OR EXISTS (SELECT 1 FROM json_each(t.definition, '$.shared.apps')
                        WHERE value = h.definition ->> '$.app') END;
END;
CREATE TRIGGER IF NOT EXISTS type_unshared_changed AFTER UPDATE OF definition ON content_types
WHEN OLD.definition ->> '$.app' IS NOT NEW.definition ->> '$.app'
    OR OLD.definition ->> '$.kind' IS NOT NEW.definition ->> '$.kind'
    OR OLD.definition ->> '$.shared' IS NOT NEW.definition ->> '$.shared' BEGIN
    DELETE FROM type_unshared WHERE holder = NEW.id;
    DELETE FROM type_unshared WHERE target = NEW.id;
    INSERT INTO type_unshared (holder, target, app)
        SELECT h.id, t.id, coalesce(h.definition ->> '$.app', '')
        FROM content_types h JOIN content_types t
        WHERE NEW.id IN (h.id, t.id) AND t.definition ->> '$.kind' IS NOT 'media'
            AND NOT CASE WHEN coalesce(h.definition ->> '$.app', '') = ''
                THEN coalesce(t.definition ->> '$.app', '') = ''
                ELSE coalesce(t.definition ->> '$.app', '') = h.definition ->> '$.app'
                    OR coalesce(t.definition ->> '$.shared.all',
                        t.definition ->> '$.shared' IS NULL
                            AND coalesce(t.definition ->> '$.app', '') = '')
                    OR EXISTS (SELECT 1 FROM json_each(t.definition, '$.shared.apps')
                        WHERE value = h.definition ->> '$.app') END;
    UPDATE record_pointers SET holders = holders WHERE type_id = NEW.id
        OR target IN (SELECT id FROM records WHERE type_id = NEW.id);
END;
CREATE TRIGGER IF NOT EXISTS type_unshared_gone AFTER DELETE ON content_types BEGIN
    DELETE FROM type_unshared WHERE holder = OLD.id;
    DELETE FROM type_unshared WHERE target = OLD.id;
    UPDATE record_pointers SET holders = holders WHERE type_id = OLD.id;
END;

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

-- Every single value an internal record holds at the top of its document, in the order a
-- query gives them (`rank`: a number, a text, a yes or no): what a plugin's query finds and
-- orders its records by without reading them. A text longer than 256 characters is only
-- counted. Kept by triggers on every write.
CREATE TABLE IF NOT EXISTS internal_record_fields (
    plugin TEXT NOT NULL,
    app    TEXT NOT NULL,
    kind   TEXT NOT NULL,
    field  TEXT NOT NULL,
    rank   INTEGER NOT NULL,
    value  ANY NOT NULL,
    record TEXT NOT NULL,
    PRIMARY KEY (plugin, app, kind, field, rank, value, record)
) STRICT, WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS internal_field_counts (
    plugin TEXT NOT NULL,
    app    TEXT NOT NULL,
    kind   TEXT NOT NULL,
    field  TEXT NOT NULL,
    long   INTEGER NOT NULL,
    n      INTEGER NOT NULL,
    PRIMARY KEY (plugin, app, kind, field, long)
) STRICT, WITHOUT ROWID;
-- The records without a single value in a field some record of their collection has had one
-- in: an order by the field reads the ones without it here. Kept by the same triggers.
CREATE TABLE IF NOT EXISTS internal_record_empties (
    plugin TEXT NOT NULL,
    app    TEXT NOT NULL,
    kind   TEXT NOT NULL,
    field  TEXT NOT NULL,
    record TEXT NOT NULL,
    PRIMARY KEY (plugin, app, kind, field, record)
) STRICT, WITHOUT ROWID;
-- A collection's records by when they were made, as a query reads it (its text).
CREATE INDEX IF NOT EXISTS internal_records_created ON internal_records(plugin, app, kind,
    created_at / 1000, created_at % 1000 = 0, created_at % 1000, id);
CREATE TRIGGER IF NOT EXISTS internal_fields_made AFTER INSERT ON internal_records BEGIN
    -- A field's first value: every record of the collection is without it until now.
    INSERT INTO internal_record_empties (plugin, app, kind, field, record)
        SELECT r.plugin, r.app, r.kind, j.key, r.id
        FROM json_each(NEW.document) j CROSS JOIN internal_records r
            ON r.plugin = NEW.plugin AND r.app = NEW.app AND r.kind = NEW.kind
        WHERE j.type IN ('integer', 'real', 'true', 'false', 'text') AND r.id <> NEW.id
        AND NOT EXISTS (SELECT 1 FROM internal_field_counts WHERE plugin = NEW.plugin
            AND app = NEW.app AND kind = NEW.kind AND field = j.key);
    INSERT INTO internal_record_fields (plugin, app, kind, field, rank, value, record)
        SELECT NEW.plugin, NEW.app, NEW.kind, key,
            CASE type WHEN 'text' THEN 1 WHEN 'true' THEN 2 WHEN 'false' THEN 2 ELSE 0 END,
            atom, NEW.id FROM json_each(NEW.document)
        WHERE type IN ('integer', 'real', 'true', 'false')
            OR (type = 'text' AND length(atom) <= 256)
        ON CONFLICT DO NOTHING;
    INSERT INTO internal_field_counts (plugin, app, kind, field, long, n)
        SELECT NEW.plugin, NEW.app, NEW.kind, key, type = 'text' AND length(atom) > 256, 1
        FROM json_each(NEW.document)
        WHERE type IN ('integer', 'real', 'true', 'false', 'text')
        ON CONFLICT (plugin, app, kind, field, long) DO UPDATE SET n = n + 1;
    INSERT INTO internal_record_empties (plugin, app, kind, field, record)
        SELECT DISTINCT plugin, app, kind, field, NEW.id FROM internal_field_counts
        WHERE plugin = NEW.plugin AND app = NEW.app AND kind = NEW.kind
        AND field NOT IN (SELECT key FROM json_each(NEW.document) WHERE type IN
            ('integer', 'real', 'true', 'false', 'text'));
END;
CREATE TRIGGER IF NOT EXISTS internal_fields_gone AFTER DELETE ON internal_records BEGIN
    DELETE FROM internal_record_fields
        WHERE (plugin, app, kind, field, rank, value, record) IN (
        SELECT OLD.plugin, OLD.app, OLD.kind, key,
            CASE type WHEN 'text' THEN 1 WHEN 'true' THEN 2 WHEN 'false' THEN 2 ELSE 0 END,
            atom, OLD.id FROM json_each(OLD.document)
        WHERE type IN ('integer', 'real', 'true', 'false')
            OR (type = 'text' AND length(atom) <= 256));
    UPDATE internal_field_counts SET n = n - 1
        WHERE (plugin, app, kind, field, long) IN (
        SELECT OLD.plugin, OLD.app, OLD.kind, key, type = 'text' AND length(atom) > 256
        FROM json_each(OLD.document)
        WHERE type IN ('integer', 'real', 'true', 'false', 'text'));
    DELETE FROM internal_record_empties WHERE plugin = OLD.plugin AND app = OLD.app
        AND kind = OLD.kind AND record = OLD.id AND field IN (SELECT field
            FROM internal_field_counts WHERE plugin = OLD.plugin AND app = OLD.app
            AND kind = OLD.kind);
END;
CREATE TRIGGER IF NOT EXISTS internal_fields_changed
AFTER UPDATE OF document ON internal_records
WHEN OLD.document <> NEW.document BEGIN
    -- A field's first value: every record of the collection is without it until now.
    INSERT INTO internal_record_empties (plugin, app, kind, field, record)
        SELECT r.plugin, r.app, r.kind, j.key, r.id
        FROM json_each(NEW.document) j CROSS JOIN internal_records r
            ON r.plugin = NEW.plugin AND r.app = NEW.app AND r.kind = NEW.kind
        WHERE j.type IN ('integer', 'real', 'true', 'false', 'text') AND r.id <> NEW.id
        AND NOT EXISTS (SELECT 1 FROM internal_field_counts WHERE plugin = NEW.plugin
            AND app = NEW.app AND kind = NEW.kind AND field = j.key);
    DELETE FROM internal_record_fields
        WHERE (plugin, app, kind, field, rank, value, record) IN (
        SELECT OLD.plugin, OLD.app, OLD.kind, key,
            CASE type WHEN 'text' THEN 1 WHEN 'true' THEN 2 WHEN 'false' THEN 2 ELSE 0 END,
            atom, OLD.id FROM json_each(OLD.document)
        WHERE type IN ('integer', 'real', 'true', 'false')
            OR (type = 'text' AND length(atom) <= 256));
    UPDATE internal_field_counts SET n = n - 1
        WHERE (plugin, app, kind, field, long) IN (
        SELECT OLD.plugin, OLD.app, OLD.kind, key, type = 'text' AND length(atom) > 256
        FROM json_each(OLD.document)
        WHERE type IN ('integer', 'real', 'true', 'false', 'text'));
    INSERT INTO internal_record_fields (plugin, app, kind, field, rank, value, record)
        SELECT NEW.plugin, NEW.app, NEW.kind, key,
            CASE type WHEN 'text' THEN 1 WHEN 'true' THEN 2 WHEN 'false' THEN 2 ELSE 0 END,
            atom, NEW.id FROM json_each(NEW.document)
        WHERE type IN ('integer', 'real', 'true', 'false')
            OR (type = 'text' AND length(atom) <= 256)
        ON CONFLICT DO NOTHING;
    INSERT INTO internal_field_counts (plugin, app, kind, field, long, n)
        SELECT NEW.plugin, NEW.app, NEW.kind, key, type = 'text' AND length(atom) > 256, 1
        FROM json_each(NEW.document)
        WHERE type IN ('integer', 'real', 'true', 'false', 'text')
        ON CONFLICT (plugin, app, kind, field, long) DO UPDATE SET n = n + 1;
    DELETE FROM internal_record_empties WHERE plugin = NEW.plugin AND app = NEW.app
        AND kind = NEW.kind AND record = NEW.id AND field IN (
            SELECT key FROM json_each(NEW.document) WHERE type IN
            ('integer', 'real', 'true', 'false', 'text'));
    INSERT INTO internal_record_empties (plugin, app, kind, field, record)
        SELECT NEW.plugin, NEW.app, NEW.kind, key, NEW.id FROM json_each(OLD.document)
        WHERE type IN ('integer', 'real', 'true', 'false', 'text')
        AND key NOT IN (SELECT key FROM json_each(NEW.document) WHERE type IN
            ('integer', 'real', 'true', 'false', 'text'));
END;

-- Whole numbers of a collection's records added up, kept from the first time a plugin asks
-- for one (`internal_sums`: which number, by its path, of all its records or of those
-- holding each value of an indexed field): a sum reads one row. A total is kept in two
-- parts, `high` times 2^32 and `low`, so no number added runs over.
CREATE TABLE IF NOT EXISTS internal_sums (
    plugin TEXT NOT NULL,
    app    TEXT NOT NULL,
    kind   TEXT NOT NULL,
    field  TEXT NOT NULL,
    path   TEXT NOT NULL,
    PRIMARY KEY (plugin, app, kind, field, path)
) STRICT, WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS internal_sum_totals (
    plugin TEXT NOT NULL,
    app    TEXT NOT NULL,
    kind   TEXT NOT NULL,
    field  TEXT NOT NULL,
    path   TEXT NOT NULL,
    value  TEXT NOT NULL,
    high   INTEGER NOT NULL,
    low    INTEGER NOT NULL,
    PRIMARY KEY (plugin, app, kind, field, path, value)
) STRICT, WITHOUT ROWID;
CREATE TRIGGER IF NOT EXISTS internal_sums_asked AFTER INSERT ON internal_sums BEGIN
    INSERT INTO internal_sum_totals (plugin, app, kind, field, path, value, high, low)
        SELECT NEW.plugin, NEW.app, NEW.kind, NEW.field, NEW.path, held,
            SUM(number >> 32), SUM(number & 4294967295) FROM (
            SELECT '' AS held, json_extract(document, NEW.path) AS number
                FROM internal_records WHERE NEW.field = '' AND plugin = NEW.plugin
                AND app = NEW.app AND kind = NEW.kind
                AND json_type(document, NEW.path) = 'integer'
            UNION ALL SELECT v.value, json_extract(r.document, NEW.path)
                FROM internal_records r JOIN internal_record_values v ON v.record = r.id
                WHERE NEW.field <> '' AND r.plugin = NEW.plugin AND r.app = NEW.app
                AND r.kind = NEW.kind AND v.field = NEW.field
                AND json_type(r.document, NEW.path) = 'integer') GROUP BY held;
END;
CREATE TRIGGER IF NOT EXISTS internal_sums_record_made AFTER INSERT ON internal_records BEGIN
    INSERT INTO internal_sum_totals (plugin, app, kind, field, path, value, high, low)
        SELECT s.plugin, s.app, s.kind, '', s.path, '',
            json_extract(NEW.document, s.path) >> 32,
            json_extract(NEW.document, s.path) & 4294967295
        FROM internal_sums s WHERE s.plugin = NEW.plugin AND s.app = NEW.app
        AND s.kind = NEW.kind AND s.field = ''
        AND json_type(NEW.document, s.path) = 'integer'
        ON CONFLICT (plugin, app, kind, field, path, value)
        DO UPDATE SET high = high + excluded.high, low = low + excluded.low;
END;
CREATE TRIGGER IF NOT EXISTS internal_sums_record_gone AFTER DELETE ON internal_records BEGIN
    UPDATE internal_sum_totals
        SET high = high - (json_extract(OLD.document, path) >> 32),
            low = low - (json_extract(OLD.document, path) & 4294967295)
        WHERE plugin = OLD.plugin AND app = OLD.app AND kind = OLD.kind AND field = ''
        AND json_type(OLD.document, path) = 'integer';
END;
CREATE TRIGGER IF NOT EXISTS internal_sums_changed
AFTER UPDATE OF document ON internal_records
WHEN OLD.document <> NEW.document AND EXISTS (SELECT 1 FROM internal_sums
    WHERE plugin = NEW.plugin AND app = NEW.app AND kind = NEW.kind) BEGIN
    INSERT INTO internal_sum_totals (plugin, app, kind, field, path, value, high, low)
        SELECT s.plugin, s.app, s.kind, s.field, s.path, ifnull(v.value, ''),
            CASE json_type(NEW.document, s.path) WHEN 'integer'
                THEN json_extract(NEW.document, s.path) >> 32 ELSE 0 END
            - CASE json_type(OLD.document, s.path) WHEN 'integer'
                THEN json_extract(OLD.document, s.path) >> 32 ELSE 0 END,
            CASE json_type(NEW.document, s.path) WHEN 'integer'
                THEN json_extract(NEW.document, s.path) & 4294967295 ELSE 0 END
            - CASE json_type(OLD.document, s.path) WHEN 'integer'
                THEN json_extract(OLD.document, s.path) & 4294967295 ELSE 0 END
        FROM internal_sums s
        LEFT JOIN internal_record_values v ON v.record = NEW.id AND v.field = s.field
        WHERE s.plugin = NEW.plugin AND s.app = NEW.app AND s.kind = NEW.kind
        AND (s.field = '' OR v.value IS NOT NULL)
        ON CONFLICT (plugin, app, kind, field, path, value)
        DO UPDATE SET high = high + excluded.high, low = low + excluded.low;
END;
CREATE TRIGGER IF NOT EXISTS internal_sums_value_made
AFTER INSERT ON internal_record_values BEGIN
    INSERT INTO internal_sum_totals (plugin, app, kind, field, path, value, high, low)
        SELECT s.plugin, s.app, s.kind, s.field, s.path, NEW.value,
            json_extract(r.document, s.path) >> 32,
            json_extract(r.document, s.path) & 4294967295
        FROM internal_records r CROSS JOIN internal_sums s ON s.plugin = r.plugin
            AND s.app = r.app AND s.kind = r.kind AND s.field = NEW.field
        WHERE r.id = NEW.record AND json_type(r.document, s.path) = 'integer'
        ON CONFLICT (plugin, app, kind, field, path, value)
        DO UPDATE SET high = high + excluded.high, low = low + excluded.low;
END;
CREATE TRIGGER IF NOT EXISTS internal_sums_value_gone
AFTER DELETE ON internal_record_values BEGIN
    INSERT INTO internal_sum_totals (plugin, app, kind, field, path, value, high, low)
        SELECT s.plugin, s.app, s.kind, s.field, s.path, OLD.value,
            -(json_extract(r.document, s.path) >> 32),
            -(json_extract(r.document, s.path) & 4294967295)
        FROM internal_records r CROSS JOIN internal_sums s ON s.plugin = r.plugin
            AND s.app = r.app AND s.kind = r.kind AND s.field = OLD.field
        WHERE r.id = OLD.record AND json_type(r.document, s.path) = 'integer'
        ON CONFLICT (plugin, app, kind, field, path, value)
        DO UPDATE SET high = high + excluded.high, low = low + excluded.low;
    DELETE FROM internal_sum_totals WHERE (plugin, app, kind, field, path, value) IN (
        SELECT s.plugin, s.app, s.kind, s.field, s.path, OLD.value
        FROM internal_records r CROSS JOIN internal_sums s ON s.plugin = r.plugin
            AND s.app = r.app AND s.kind = r.kind AND s.field = OLD.field
        WHERE r.id = OLD.record) AND high = 0 AND low = 0;
END;

-- How many records each collection holds (field ''), and how many hold each value of each
-- indexed field: a count reads one row. Kept by triggers on every write.
CREATE TABLE IF NOT EXISTS internal_record_counts (
    plugin TEXT NOT NULL,
    app    TEXT NOT NULL,
    kind   TEXT NOT NULL,
    field  TEXT NOT NULL,
    value  TEXT NOT NULL,
    n      INTEGER NOT NULL,
    PRIMARY KEY (field, plugin, app, kind, value)
) STRICT, WITHOUT ROWID;
CREATE TRIGGER IF NOT EXISTS internal_record_counts_made
AFTER INSERT ON internal_records BEGIN
    INSERT INTO internal_record_counts (plugin, app, kind, field, value, n)
        VALUES (NEW.plugin, NEW.app, NEW.kind, '', '', 1)
        ON CONFLICT (plugin, app, kind, field, value) DO UPDATE SET n = n + 1;
END;
-- Its values go first, while it is still there to say whose they were.
CREATE TRIGGER IF NOT EXISTS internal_record_counts_gone
BEFORE DELETE ON internal_records BEGIN
    DELETE FROM internal_record_values WHERE record = OLD.id;
    UPDATE internal_record_counts SET n = n - 1 WHERE plugin = OLD.plugin AND app = OLD.app
        AND kind = OLD.kind AND field = '' AND value = '';
    DELETE FROM internal_record_counts WHERE plugin = OLD.plugin AND app = OLD.app
        AND kind = OLD.kind AND field = '' AND value = '' AND n = 0;
END;
CREATE TRIGGER IF NOT EXISTS internal_record_counts_value_made
AFTER INSERT ON internal_record_values BEGIN
    INSERT INTO internal_record_counts (plugin, app, kind, field, value, n)
        SELECT plugin, app, kind, NEW.field, NEW.value, 1 FROM internal_records
        WHERE id = NEW.record
        ON CONFLICT (plugin, app, kind, field, value) DO UPDATE SET n = n + 1;
END;
CREATE TRIGGER IF NOT EXISTS internal_record_counts_value_gone
AFTER DELETE ON internal_record_values BEGIN
    UPDATE internal_record_counts SET n = n - 1 WHERE field = OLD.field AND value = OLD.value
        AND (plugin, app, kind) = (SELECT plugin, app, kind FROM internal_records
            WHERE id = OLD.record);
    DELETE FROM internal_record_counts WHERE field = OLD.field AND value = OLD.value AND n = 0
        AND (plugin, app, kind) = (SELECT plugin, app, kind FROM internal_records
            WHERE id = OLD.record);
END;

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

-- The state the last merge written here left each unit in; forgotten when it is taken back.
CREATE TABLE IF NOT EXISTS merge_held (
    unit TEXT PRIMARY KEY,
    hash TEXT NOT NULL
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

-- A branch's diff kept as it is built, in the branch's own database: each unit the branch
-- touched, merged three ways, a row each, read a page at a time and counted with COUNT().
CREATE TABLE IF NOT EXISTS merge_diff (
    unit      TEXT PRIMARY KEY,
    rank      INTEGER NOT NULL,
    kind      TEXT NOT NULL,
    grp       TEXT NOT NULL,
    label     TEXT NOT NULL,
    change    TEXT NOT NULL,
    detail    TEXT NOT NULL,
    base      TEXT NOT NULL,
    theirs    TEXT NOT NULL,
    ours      TEXT NOT NULL,
    merged    TEXT NOT NULL,
    conflicts TEXT NOT NULL,
    unchanged INTEGER NOT NULL,
    activity  INTEGER NOT NULL
) STRICT;
CREATE INDEX IF NOT EXISTS merge_diff_order ON merge_diff (rank, unit);
CREATE INDEX IF NOT EXISTS merge_diff_counts ON merge_diff (kind, change);

-- How far a branch's kept diff has followed what the copy it merges into wrote since the
-- branch was made: that copy's newest activity whose units are merged again, and its last unit.
CREATE TABLE IF NOT EXISTS merge_seen (
    id       INTEGER PRIMARY KEY CHECK (id = 1),
    activity INTEGER NOT NULL,
    unit     TEXT NOT NULL
) STRICT;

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
CREATE INDEX IF NOT EXISTS activity_units_written ON activity_units (activity, unit);
CREATE TRIGGER IF NOT EXISTS activity_units_kept AFTER INSERT ON activity BEGIN
    INSERT OR IGNORE INTO activity_units (unit, activity)
        SELECT value, NEW.id FROM json_each(NEW.units) WHERE json_valid(NEW.units);
END;
