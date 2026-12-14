const std = @import("std");
const db = @import("../../db.zig");

pub const one_way = false;

/// Types' default access as rows, a generation raised on every schema write, activity units
/// as rows and an index on references: reads that never parse JSON per row. Each type's
/// records and live values counted, and its records indexed in id, created and updated
/// order: a page in any order costs the same however many records the type has. Searchable
/// text in tables of its own, found by its owner. Broken references kept as rows, changed
/// with what they are about.
pub fn up(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    try type_access(connection);
    try access_by_type(connection);
    try schema_generation(connection);
    try activity_units(connection);
    try record_links(connection);
    try record_counts(connection);
    try records_in_order(connection);
    try records_by_status(connection);
    try search_by_owner(connection);
    try health_cases(connection);
    try internal_record_counts(connection);
    try internal_fields(connection);
    try connection.exec(internal_sums);
    try media_facets(connection);
    try accounts_by_type(connection);
    std.debug.assert(try db.schema.has_column(connection, "type_access", "who"));
}

/// Who each type is open to by default, as rows beside its definition, kept by triggers when
/// a definition is written: a read never parses a definition per record to find it.
fn type_access(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS type_access (
        \\    type_id TEXT NOT NULL REFERENCES content_types(id) ON DELETE CASCADE,
        \\    who     TEXT NOT NULL,
        \\    PRIMARY KEY (type_id, who)
        \\) STRICT, WITHOUT ROWID;
        \\CREATE TRIGGER IF NOT EXISTS type_access_made AFTER INSERT ON content_types BEGIN
        \\    INSERT OR IGNORE INTO type_access (type_id, who)
        \\        SELECT NEW.id, value FROM json_each(NEW.definition, '$.access');
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS type_access_changed
        \\AFTER UPDATE OF definition ON content_types BEGIN
        \\    DELETE FROM type_access WHERE type_id = NEW.id;
        \\    INSERT OR IGNORE INTO type_access (type_id, who)
        \\        SELECT NEW.id, value FROM json_each(NEW.definition, '$.access');
        \\END;
    );
    try connection.exec(
        "INSERT OR IGNORE INTO type_access (type_id, who) " ++
            "SELECT content_types.id, value FROM content_types, " ++
            "json_each(content_types.definition, '$.access')",
    );
}

/// Who each type's records name in rows of their own, kept by triggers (`schema.sql`) and
/// counted once from the rows already there.
fn access_by_type(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    const counted = try db.schema.has_table(connection, "access_by_type");

    try connection.exec(access_tables);

    if (!counted) {
        try connection.exec("INSERT INTO access_by_type (type_id, who, n) " ++
            "SELECT r.type_id, a.who, COUNT(*) FROM access a JOIN records r ON r.id = a.target " ++
            "GROUP BY r.type_id, a.who");
    }
}

const access_tables =
    \\-- Who the records of each type name in rows of their own, and how many rows name each:
    \\-- whether any has its own, and who they are, without reading them. Kept by triggers.
    \\CREATE TABLE IF NOT EXISTS access_by_type (
    \\    type_id TEXT NOT NULL,
    \\    who     TEXT NOT NULL,
    \\    n       INTEGER NOT NULL,
    \\    PRIMARY KEY (type_id, who)
    \\) STRICT, WITHOUT ROWID;
    \\CREATE TRIGGER IF NOT EXISTS access_by_type_made AFTER INSERT ON access BEGIN
    \\    INSERT INTO access_by_type (type_id, who, n)
    \\        SELECT type_id, NEW.who, 1 FROM records WHERE id = NEW.target
    \\        ON CONFLICT (type_id, who) DO UPDATE SET n = n + 1;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS access_by_type_gone AFTER DELETE ON access BEGIN
    \\    UPDATE access_by_type SET n = n - 1 WHERE who = OLD.who
    \\        AND type_id = (SELECT type_id FROM records WHERE id = OLD.target);
    \\    DELETE FROM access_by_type WHERE who = OLD.who AND n = 0
    \\        AND type_id = (SELECT type_id FROM records WHERE id = OLD.target);
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS access_by_type_moved AFTER UPDATE OF target, who ON access
    \\WHEN OLD.target <> NEW.target OR OLD.who <> NEW.who BEGIN
    \\    UPDATE access_by_type SET n = n - 1 WHERE who = OLD.who
    \\        AND type_id = (SELECT type_id FROM records WHERE id = OLD.target);
    \\    DELETE FROM access_by_type WHERE who = OLD.who AND n = 0
    \\        AND type_id = (SELECT type_id FROM records WHERE id = OLD.target);
    \\    INSERT INTO access_by_type (type_id, who, n)
    \\        SELECT type_id, NEW.who, 1 FROM records WHERE id = NEW.target
    \\        ON CONFLICT (type_id, who) DO UPDATE SET n = n + 1;
    \\END;
    \\-- A record's rows go first, while it is still there to say its type.
    \\CREATE TRIGGER IF NOT EXISTS access_by_type_record_gone BEFORE DELETE ON records BEGIN
    \\    DELETE FROM access WHERE target = OLD.id;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS access_by_type_retyped BEFORE UPDATE OF type_id ON records
    \\WHEN OLD.type_id <> NEW.type_id BEGIN
    \\    UPDATE access_by_type SET n = n - (SELECT count(*) FROM access a
    \\        WHERE a.target = OLD.id AND a.who = access_by_type.who) WHERE type_id = OLD.type_id;
    \\    DELETE FROM access_by_type WHERE type_id = OLD.type_id AND n = 0;
    \\    INSERT INTO access_by_type (type_id, who, n)
    \\        SELECT NEW.type_id, who, 1 FROM access WHERE target = OLD.id
    \\        ON CONFLICT (type_id, who) DO UPDATE SET n = n + 1;
    \\END;
;

/// Raised by the database on every write to a definition, whichever process makes it: a
/// process keeping decoded definitions from request to request reads them again only then.
fn schema_generation(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS schema_generation (
        \\    id INTEGER PRIMARY KEY CHECK (id = 1),
        \\    n  INTEGER NOT NULL
        \\) STRICT;
        \\INSERT OR IGNORE INTO schema_generation (id, n) VALUES (1, 0);
        \\CREATE TRIGGER IF NOT EXISTS schema_generation_content_types_insert
        \\AFTER INSERT ON content_types BEGIN
        \\    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS schema_generation_content_types_update
        \\AFTER UPDATE ON content_types BEGIN
        \\    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS schema_generation_content_types_delete
        \\AFTER DELETE ON content_types BEGIN
        \\    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS schema_generation_field_groups_insert
        \\AFTER INSERT ON field_groups BEGIN
        \\    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS schema_generation_field_groups_update
        \\AFTER UPDATE ON field_groups BEGIN
        \\    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS schema_generation_field_groups_delete
        \\AFTER DELETE ON field_groups BEGIN
        \\    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS schema_generation_taxonomies_insert
        \\AFTER INSERT ON taxonomies BEGIN
        \\    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS schema_generation_taxonomies_update
        \\AFTER UPDATE ON taxonomies BEGIN
        \\    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS schema_generation_taxonomies_delete
        \\AFTER DELETE ON taxonomies BEGIN
        \\    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS schema_generation_settings_insert
        \\AFTER INSERT ON settings BEGIN
        \\    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS schema_generation_settings_update
        \\AFTER UPDATE ON settings BEGIN
        \\    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS schema_generation_settings_delete
        \\AFTER DELETE ON settings BEGIN
        \\    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS schema_generation_sandboxed_plugins_insert
        \\AFTER INSERT ON sandboxed_plugins BEGIN
        \\    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS schema_generation_sandboxed_plugins_update
        \\AFTER UPDATE ON sandboxed_plugins BEGIN
        \\    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS schema_generation_sandboxed_plugins_delete
        \\AFTER DELETE ON sandboxed_plugins BEGIN
        \\    UPDATE schema_generation SET n = n + 1 WHERE id = 1;
        \\END;
    );
}

/// Each activity entry's units as rows, filled as it is written: a filter by unit reads an
/// index, never every entry's list.
fn activity_units(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS activity_units (
        \\    unit     TEXT NOT NULL,
        \\    activity INTEGER NOT NULL REFERENCES activity(id),
        \\    PRIMARY KEY (unit, activity)
        \\) STRICT, WITHOUT ROWID;
        \\CREATE TRIGGER IF NOT EXISTS activity_units_kept AFTER INSERT ON activity BEGIN
        \\    INSERT OR IGNORE INTO activity_units (unit, activity)
        \\        SELECT value, NEW.id FROM json_each(NEW.units) WHERE json_valid(NEW.units);
        \\END;
    );
    try connection.exec(
        "INSERT OR IGNORE INTO activity_units (unit, activity) " ++
            "SELECT value, activity.id FROM activity, json_each(activity.units) " ++
            "WHERE json_valid(activity.units)",
    );
}

/// Every reference in the order Health reads them: a page of them is a seek.
fn record_links(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    try connection.exec("CREATE INDEX IF NOT EXISTS record_values_links " ++
        "ON record_values(value, record, field) WHERE kind = 'ref'");
}

/// How many records each type has and how many live values each field has, kept by
/// triggers (`schema.sql`), counted once from the rows already there.
fn record_counts(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    const counted = try db.schema.has_table(connection, "record_counts");

    try connection.exec(counting);

    if (counted) {
        return;
    }

    try connection.exec("INSERT INTO record_counts (type_id, field, n) " ++
        "SELECT type_id, '', COUNT(*) FROM records GROUP BY type_id");
    try connection.exec("INSERT INTO record_counts (type_id, field, n) " ++
        "SELECT type_id, field, COUNT(*) FROM record_values " ++
        "WHERE slot = 'live' AND ordinal = 0 AND kind NOT IN ('ref', 'long') " ++
        "AND instr(field, '.') = 0 GROUP BY type_id, field");
    try connection.exec(
        \\INSERT INTO record_empties (type_id, field, status, record)
        \\    SELECT r.type_id, c.field, r.status, r.id
        \\    FROM record_counts c JOIN records r ON r.type_id = c.type_id
        \\    WHERE c.field <> '' AND c.field NOT GLOB '*[@~]*'
        \\    AND NOT EXISTS (SELECT 1 FROM record_values v WHERE v.record = r.id
        \\        AND v.slot = 'live' AND v.field = c.field AND v.ordinal = 0
        \\        AND v.kind NOT IN ('ref', 'long'))
        \\    ORDER BY 1, 2, 3, 4;
    );
}

const counting =
    \\-- How many records each type has (field '') and how many live values each of its own
    \\-- fields has (ordinal 0; no references, long text or fields inside groups, which no query
    \\-- orders by): a list in a field's order knows no record lacks the field when the two
    \\-- match, without reading any. Kept by triggers on every write.
    \\CREATE TABLE IF NOT EXISTS record_counts (
    \\    type_id TEXT NOT NULL,
    \\    field   TEXT NOT NULL,
    \\    n       INTEGER NOT NULL,
    \\    PRIMARY KEY (type_id, field)
    \\) STRICT, WITHOUT ROWID;
    \\-- The records without a live value in a field some record of their type has had one in: a
    \\-- list in a field's order reads the ones without it here, however few they are among the
    \\-- rest. Kept by the same triggers.
    \\CREATE TABLE IF NOT EXISTS record_empties (
    \\    type_id TEXT NOT NULL,
    \\    field   TEXT NOT NULL,
    \\    status  TEXT NOT NULL,
    \\    record  TEXT NOT NULL,
    \\    PRIMARY KEY (type_id, field, status, record)
    \\) STRICT, WITHOUT ROWID;
    \\CREATE TRIGGER IF NOT EXISTS record_counts_record_made AFTER INSERT ON records BEGIN
    \\    INSERT INTO record_counts (type_id, field, n) VALUES (NEW.type_id, '', 1)
    \\        ON CONFLICT (type_id, field) DO UPDATE SET n = n + 1;
    \\    INSERT INTO record_empties (type_id, field, status, record)
    \\        SELECT NEW.type_id, field, NEW.status, NEW.id FROM record_counts
    \\        WHERE type_id = NEW.type_id AND field <> '' AND field NOT GLOB '*[@~]*';
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS record_counts_record_gone AFTER DELETE ON records BEGIN
    \\    UPDATE record_counts SET n = n - 1 WHERE type_id = OLD.type_id AND field = '';
    \\    DELETE FROM record_empties WHERE type_id = OLD.type_id AND status = OLD.status
    \\        AND record = OLD.id
    \\        AND field IN (SELECT field FROM record_counts WHERE type_id = OLD.type_id);
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS record_counts_record_moved
    \\AFTER UPDATE OF status ON records
    \\WHEN OLD.type_id = NEW.type_id AND OLD.status <> NEW.status BEGIN
    \\    UPDATE record_empties SET status = NEW.status WHERE type_id = OLD.type_id
    \\        AND status = OLD.status AND record = OLD.id
    \\        AND field IN (SELECT field FROM record_counts WHERE type_id = OLD.type_id);
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS record_counts_record_retyped
    \\AFTER UPDATE OF type_id ON records WHEN OLD.type_id <> NEW.type_id BEGIN
    \\    UPDATE record_counts SET n = n - 1 WHERE type_id = OLD.type_id AND field = '';
    \\    INSERT INTO record_counts (type_id, field, n) VALUES (NEW.type_id, '', 1)
    \\        ON CONFLICT (type_id, field) DO UPDATE SET n = n + 1;
    \\    DELETE FROM record_empties WHERE type_id = OLD.type_id AND status = OLD.status
    \\        AND record = OLD.id
    \\        AND field IN (SELECT field FROM record_counts WHERE type_id = OLD.type_id);
    \\    INSERT INTO record_empties (type_id, field, status, record)
    \\        SELECT NEW.type_id, c.field, NEW.status, NEW.id FROM record_counts c
    \\        WHERE c.type_id = NEW.type_id AND c.field <> '' AND c.field NOT GLOB '*[@~]*'
    \\        AND NOT EXISTS (SELECT 1 FROM record_values v WHERE v.record = NEW.id
    \\            AND v.slot = 'live' AND v.field = c.field AND v.ordinal = 0
    \\            AND v.type_id = NEW.type_id AND v.kind NOT IN ('ref', 'long'));
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS record_counts_value_made AFTER INSERT ON record_values
    \\WHEN NEW.slot = 'live' AND NEW.ordinal = 0 AND NEW.kind NOT IN ('ref', 'long')
    \\    AND instr(NEW.field, '.') = 0 BEGIN
    \\    -- The field's first value: every record of the type is without it until now.
    \\    INSERT INTO record_empties (type_id, field, status, record)
    \\        SELECT r.type_id, NEW.field, r.status, r.id FROM (SELECT NEW.type_id AS first
    \\            WHERE NEW.field NOT GLOB '*[.@~]*' AND NOT EXISTS (SELECT 1 FROM record_counts
    \\                WHERE type_id = NEW.type_id AND field = NEW.field)) f
    \\        CROSS JOIN records r ON r.type_id = f.first;
    \\    INSERT INTO record_counts (type_id, field, n) VALUES (NEW.type_id, NEW.field, 1)
    \\        ON CONFLICT (type_id, field) DO UPDATE SET n = n + 1;
    \\    DELETE FROM record_empties WHERE type_id = NEW.type_id AND field = NEW.field
    \\        AND status = (SELECT status FROM records WHERE id = NEW.record)
    \\        AND record = NEW.record;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS record_counts_value_gone AFTER DELETE ON record_values
    \\WHEN OLD.slot = 'live' AND OLD.ordinal = 0 AND OLD.kind NOT IN ('ref', 'long')
    \\    AND instr(OLD.field, '.') = 0 BEGIN
    \\    UPDATE record_counts SET n = n - 1 WHERE type_id = OLD.type_id AND field = OLD.field;
    \\    INSERT INTO record_empties (type_id, field, status, record)
    \\        SELECT type_id, OLD.field, status, id FROM records
    \\        WHERE id = OLD.record AND +type_id = OLD.type_id AND OLD.field NOT GLOB '*[@~]*'
    \\        AND EXISTS (SELECT 1 FROM record_counts
    \\            WHERE type_id = OLD.type_id AND field = OLD.field);
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS record_counts_value_moved AFTER UPDATE ON record_values
    \\WHEN (OLD.slot = 'live' AND OLD.ordinal = 0)
    \\    OR (NEW.slot = 'live' AND NEW.ordinal = 0) BEGIN
    \\    UPDATE record_counts SET n = n - 1 WHERE OLD.slot = 'live' AND OLD.ordinal = 0
    \\        AND OLD.kind NOT IN ('ref', 'long') AND instr(OLD.field, '.') = 0
    \\        AND type_id = OLD.type_id AND field = OLD.field;
    \\    INSERT INTO record_empties (type_id, field, status, record)
    \\        SELECT type_id, OLD.field, status, id FROM records
    \\        WHERE id = OLD.record AND +type_id = OLD.type_id AND OLD.slot = 'live'
    \\        AND OLD.ordinal = 0 AND OLD.kind NOT IN ('ref', 'long')
    \\        AND OLD.field NOT GLOB '*[.@~]*';
    \\    INSERT INTO record_empties (type_id, field, status, record)
    \\        SELECT r.type_id, NEW.field, r.status, r.id FROM (SELECT NEW.type_id AS first
    \\            WHERE NEW.field NOT GLOB '*[.@~]*' AND NEW.slot = 'live' AND NEW.ordinal = 0
    \\            AND NEW.kind NOT IN ('ref', 'long')
    \\            AND NOT EXISTS (SELECT 1 FROM record_counts
    \\                WHERE type_id = NEW.type_id AND field = NEW.field)) f
    \\        CROSS JOIN records r ON r.type_id = f.first;
    \\    INSERT INTO record_counts (type_id, field, n)
    \\        SELECT NEW.type_id, NEW.field, 1 WHERE NEW.slot = 'live' AND NEW.ordinal = 0
    \\        AND NEW.kind NOT IN ('ref', 'long') AND instr(NEW.field, '.') = 0
    \\        ON CONFLICT (type_id, field) DO UPDATE SET n = n + 1;
    \\    DELETE FROM record_empties WHERE NEW.slot = 'live' AND NEW.ordinal = 0
    \\        AND NEW.kind NOT IN ('ref', 'long')
    \\        AND type_id = NEW.type_id AND field = NEW.field
    \\        AND status = (SELECT status FROM records WHERE id = NEW.record)
    \\        AND record = NEW.record;
    \\END;
;

/// A type's records in id, created and updated order, as a query reads each.
fn records_in_order(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    try connection.exec(
        \\-- A type's records in id, created or updated order, each time as a query reads it (its
        \\-- text: the second, then the ones with milliseconds before the one without, then the
        \\-- milliseconds), so a page in that order is a walk, never a sort of every record.
        \\CREATE INDEX IF NOT EXISTS records_by_id ON records(type_id, id);
        \\CREATE INDEX IF NOT EXISTS records_by_created ON records(type_id, created_at / 1000,
        \\    created_at % 1000 = 0, created_at % 1000, id);
        \\CREATE INDEX IF NOT EXISTS records_by_updated ON records(type_id, updated_at / 1000,
        \\    updated_at % 1000 = 0, updated_at % 1000, id);
    );
}

/// A type's records in one status as last saved or made, by id within a moment, and how many
/// there are in each, kept by triggers (`schema.sql`).
fn records_by_status(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    if (try db.schema.has_table(connection, "record_statuses")) {
        return;
    }

    // Until now without the id.
    try connection.exec("DROP INDEX IF EXISTS records_list");
    try connection.exec(status_tables);
    try connection.exec("INSERT INTO record_statuses (type_id, status, n) " ++
        "SELECT type_id, status, COUNT(*) FROM records GROUP BY type_id, status");
}

const status_tables =
    \\-- A type's records in one status, as last saved or as made: what a list walks.
    \\CREATE INDEX IF NOT EXISTS records_list ON records(type_id, status, updated_at, id);
    \\CREATE INDEX IF NOT EXISTS records_made ON records(type_id, status, created_at, id);
    \\-- How many records each type has in each status: how many a list holds, and which ones a
    \\-- list has any in, without reading them. Kept by triggers on every write.
    \\CREATE TABLE IF NOT EXISTS record_statuses (
    \\    type_id TEXT NOT NULL,
    \\    status  TEXT NOT NULL,
    \\    n       INTEGER NOT NULL,
    \\    PRIMARY KEY (type_id, status)
    \\) STRICT, WITHOUT ROWID;
    \\CREATE TRIGGER IF NOT EXISTS record_statuses_made AFTER INSERT ON records BEGIN
    \\    INSERT INTO record_statuses (type_id, status, n) VALUES (NEW.type_id, NEW.status, 1)
    \\        ON CONFLICT (type_id, status) DO UPDATE SET n = n + 1;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS record_statuses_gone AFTER DELETE ON records BEGIN
    \\    UPDATE record_statuses SET n = n - 1 WHERE type_id = OLD.type_id AND status = OLD.status;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS record_statuses_moved AFTER UPDATE OF type_id, status ON records
    \\WHEN OLD.type_id <> NEW.type_id OR OLD.status <> NEW.status BEGIN
    \\    UPDATE record_statuses SET n = n - 1 WHERE type_id = OLD.type_id AND status = OLD.status;
    \\    INSERT INTO record_statuses (type_id, status, n) VALUES (NEW.type_id, NEW.status, 1)
    \\        ON CONFLICT (type_id, status) DO UPDATE SET n = n + 1;
    \\END;
;

/// Searchable text in an ordinary table, found by its owner, with the full-text index over it
/// kept by triggers (`schema.sql`): the full-text table itself finds an owner's text only by
/// reading all of it.
fn search_by_owner(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    inline for (.{ "record_search", "term_search", "user_search" }) |name| {
        if (!try db.schema.has_table(connection, name ++ "_index")) {
            try connection.exec(std.fmt.comptimePrint(search_moved, .{
                .name = name,
            }));
        }
    }
}

/// The text moved over before the triggers are there, and indexed once.
const search_moved =
    \\ALTER TABLE {[name]s} RENAME TO {[name]s}_old;
    \\CREATE TABLE {[name]s} (
    \\    id      INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    record  TEXT NOT NULL,
    \\    slot    TEXT NOT NULL,
    \\    type_id TEXT NOT NULL,
    \\    field   TEXT NOT NULL,
    \\    text    TEXT NOT NULL
    \\) STRICT;
    \\INSERT INTO {[name]s} (record, slot, type_id, field, text)
    \\    SELECT record, slot, type_id, field, text FROM {[name]s}_old;
    \\DROP TABLE {[name]s}_old;
    \\CREATE INDEX {[name]s}_record ON {[name]s}(record, slot);
    \\CREATE VIRTUAL TABLE {[name]s}_index USING fts5(
    \\    text,
    \\    content='{[name]s}',
    \\    content_rowid='id'
    \\);
    \\INSERT INTO {[name]s}_index ({[name]s}_index) VALUES ('rebuild');
    \\CREATE TRIGGER {[name]s}_made AFTER INSERT ON {[name]s} BEGIN
    \\    INSERT INTO {[name]s}_index (rowid, text) VALUES (NEW.id, NEW.text);
    \\END;
    \\CREATE TRIGGER {[name]s}_gone AFTER DELETE ON {[name]s} BEGIN
    \\    INSERT INTO {[name]s}_index ({[name]s}_index, rowid, text)
    \\        VALUES ('delete', OLD.id, OLD.text);
    \\END;
    \\CREATE TRIGGER {[name]s}_changed AFTER UPDATE OF id, text ON {[name]s} BEGIN
    \\    INSERT INTO {[name]s}_index ({[name]s}_index, rowid, text)
    \\        VALUES ('delete', OLD.id, OLD.text);
    \\    INSERT INTO {[name]s}_index (rowid, text) VALUES (NEW.id, NEW.text);
    \\END;
;

/// Health's broken references as rows, with how many records point at each target, kept by
/// triggers (`schema.sql`) and worked out once from the references already there.
fn health_cases(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    const filled = try db.schema.has_table(connection, "record_pointers");

    try connection.exec(health_tables);

    if (!filled) {
        try connection.exec(health_filled);
    }
}

const health_tables =
    \\-- How many records of each type point at each target (a record, term or person), live or
    \\-- pending, those in the trash left out: whether a target is broken, and for how many, is
    \\-- known without reading who points at it. Kept by triggers on every write.
    \\CREATE TABLE IF NOT EXISTS record_pointers (
    \\    target  TEXT NOT NULL,
    \\    type_id TEXT NOT NULL,
    \\    holders INTEGER NOT NULL,
    \\    PRIMARY KEY (target, type_id)
    \\) STRICT, WITHOUT ROWID;
    \\CREATE INDEX IF NOT EXISTS record_pointers_type ON record_pointers(type_id);
    \\
    \\-- The types whose records may not point at another type's: it is not shared with their app
    \\-- (`app`, '' for a Global type). Kept by triggers when a definition's sharing changes.
    \\CREATE TABLE IF NOT EXISTS type_unshared (
    \\    holder TEXT NOT NULL,
    \\    target TEXT NOT NULL,
    \\    app    TEXT NOT NULL,
    \\    PRIMARY KEY (holder, target)
    \\) STRICT, WITHOUT ROWID;
    \\CREATE INDEX IF NOT EXISTS type_unshared_target ON type_unshared(target, app);
    \\
    \\-- Health's broken references, one row per target and, when its type is not shared, per app
    \\-- whose records point at it; `kept` when someone left it as it is and nothing changed since.
    \\-- Worked out again for one target by `health_cases_again`, whatever about it changed.
    \\CREATE TABLE IF NOT EXISTS health_cases (
    \\    target  TEXT NOT NULL,
    \\    app     TEXT NOT NULL,
    \\    reason  TEXT NOT NULL,
    \\    holders INTEGER NOT NULL,
    \\    kept    INTEGER NOT NULL,
    \\    PRIMARY KEY (target, app)
    \\) STRICT, WITHOUT ROWID;
    \\CREATE INDEX IF NOT EXISTS health_cases_open ON health_cases(target, app) WHERE kept = 0;
    \\
    \\-- How many cases are open (kept 0) and kept (kept 1).
    \\CREATE TABLE IF NOT EXISTS health_totals (
    \\    kept INTEGER PRIMARY KEY CHECK (kept IN (0, 1)),
    \\    n    INTEGER NOT NULL
    \\) STRICT;
    \\INSERT OR IGNORE INTO health_totals (kept, n) VALUES (0, 0), (1, 0);
    \\CREATE TRIGGER IF NOT EXISTS health_totals_made AFTER INSERT ON health_cases BEGIN
    \\    UPDATE health_totals SET n = n + 1 WHERE kept = NEW.kept;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS health_totals_gone AFTER DELETE ON health_cases BEGIN
    \\    UPDATE health_totals SET n = n - 1 WHERE kept = OLD.kept;
    \\END;
    \\
    \\-- The one place that decides what is broken. Every other trigger only touches the target's
    \\-- rows in `record_pointers`.
    \\CREATE TRIGGER IF NOT EXISTS health_cases_again AFTER UPDATE ON record_pointers BEGIN
    \\    DELETE FROM health_cases WHERE target = NEW.target;
    \\    INSERT INTO health_cases (target, app, reason, holders, kept)
    \\        SELECT NEW.target, found.app, found.reason, found.holders, kept.target IS NOT NULL
    \\        FROM (
    \\            SELECT CASE WHEN r.status <> 'trashed' THEN u.app ELSE '' END AS app,
    \\                min(CASE WHEN r.id IS NULL AND m.id IS NULL THEN 'gone'
    \\                    WHEN coalesce(r.status, m.status) = 'trashed' THEN 'deleted'
    \\                    ELSE 'not_shared' END) AS reason,
    \\                sum(p.holders) AS holders
    \\            FROM record_pointers p
    \\            LEFT JOIN records r ON r.id = p.target
    \\            LEFT JOIN terms m ON m.id = p.target
    \\            LEFT JOIN type_unshared u ON u.holder = p.type_id AND u.target = r.type_id
    \\            WHERE p.target = NEW.target AND p.holders > 0
    \\                AND (m.id IS NULL OR m.status = 'trashed')
    \\                AND (r.id IS NULL OR r.status = 'trashed' OR u.holder IS NOT NULL)
    \\                AND NOT EXISTS (SELECT 1 FROM users WHERE id = NEW.target)
    \\            GROUP BY 1
    \\        ) AS found
    \\        LEFT JOIN health_kept kept ON kept.target = NEW.target AND kept.app = found.app
    \\            AND kept.reason = found.reason AND kept.holders = found.holders;
    \\END;
    \\
    \\-- A record counts once for a target, however many of its fields and slots point at it.
    \\CREATE TRIGGER IF NOT EXISTS record_pointers_value_made AFTER INSERT ON record_values
    \\WHEN NEW.kind = 'ref' AND NEW.slot IN ('live', 'pending')
    \\    AND NOT EXISTS (SELECT 1 FROM records WHERE id = NEW.record AND status = 'trashed')
    \\    AND NOT EXISTS (SELECT 1 FROM record_values WHERE value = NEW.value
    \\        AND record = NEW.record AND kind = 'ref' AND slot IN ('live', 'pending')
    \\        AND type_id = NEW.type_id AND rowid <> NEW.rowid) BEGIN
    \\    INSERT INTO record_pointers (target, type_id, holders) VALUES (NEW.value, NEW.type_id, 0)
    \\        ON CONFLICT (target, type_id) DO NOTHING;
    \\    UPDATE record_pointers SET holders = holders + 1
    \\        WHERE target = NEW.value AND type_id = NEW.type_id;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS record_pointers_value_gone AFTER DELETE ON record_values
    \\WHEN OLD.kind = 'ref' AND OLD.slot IN ('live', 'pending')
    \\    AND NOT EXISTS (SELECT 1 FROM records WHERE id = OLD.record AND status = 'trashed')
    \\    AND NOT EXISTS (SELECT 1 FROM record_values WHERE value = OLD.value
    \\        AND record = OLD.record AND kind = 'ref' AND slot IN ('live', 'pending')
    \\        AND type_id = OLD.type_id) BEGIN
    \\    UPDATE record_pointers SET holders = holders - 1
    \\        WHERE target = OLD.value AND type_id = OLD.type_id;
    \\    DELETE FROM record_pointers
    \\        WHERE target = OLD.value AND type_id = OLD.type_id AND holders = 0;
    \\END;
    \\-- A value changed in place, or moved to or from a slot that counts (never pending to live,
    \\-- which every publish does).
    \\CREATE TRIGGER IF NOT EXISTS record_pointers_value_left AFTER UPDATE ON record_values
    \\WHEN OLD.kind = 'ref' AND OLD.slot IN ('live', 'pending')
    \\    AND NOT EXISTS (SELECT 1 FROM records WHERE id = OLD.record AND status = 'trashed')
    \\    AND NOT EXISTS (SELECT 1 FROM record_values WHERE value = OLD.value
    \\        AND record = OLD.record AND kind = 'ref' AND slot IN ('live', 'pending')
    \\        AND type_id = OLD.type_id) BEGIN
    \\    UPDATE record_pointers SET holders = holders - 1
    \\        WHERE target = OLD.value AND type_id = OLD.type_id;
    \\    DELETE FROM record_pointers
    \\        WHERE target = OLD.value AND type_id = OLD.type_id AND holders = 0;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS record_pointers_value_came AFTER UPDATE ON record_values
    \\WHEN NEW.kind = 'ref' AND NEW.slot IN ('live', 'pending')
    \\    AND NOT (OLD.kind = 'ref' AND OLD.slot IN ('live', 'pending') AND OLD.value = NEW.value
    \\        AND OLD.record = NEW.record AND OLD.type_id = NEW.type_id)
    \\    AND NOT EXISTS (SELECT 1 FROM records WHERE id = NEW.record AND status = 'trashed')
    \\    AND NOT EXISTS (SELECT 1 FROM record_values WHERE value = NEW.value
    \\        AND record = NEW.record AND kind = 'ref' AND slot IN ('live', 'pending')
    \\        AND type_id = NEW.type_id AND rowid <> NEW.rowid) BEGIN
    \\    INSERT INTO record_pointers (target, type_id, holders) VALUES (NEW.value, NEW.type_id, 0)
    \\        ON CONFLICT (target, type_id) DO NOTHING;
    \\    UPDATE record_pointers SET holders = holders + 1
    \\        WHERE target = NEW.value AND type_id = NEW.type_id;
    \\END;
    \\
    \\-- A record into the trash takes its pointers out of the counts, out of it puts them back;
    \\-- one deleted lets go of them while it is still there to say it was in the trash.
    \\CREATE TRIGGER IF NOT EXISTS record_pointers_holder_trashed AFTER UPDATE OF status ON records
    \\WHEN NEW.status = 'trashed' AND OLD.status <> 'trashed' BEGIN
    \\    UPDATE record_pointers SET holders = holders - 1 WHERE (target, type_id) IN (
    \\        SELECT value, type_id FROM record_values
    \\        WHERE record = NEW.id AND kind = 'ref' AND slot IN ('live', 'pending'));
    \\    DELETE FROM record_pointers WHERE holders = 0 AND (target, type_id) IN (
    \\        SELECT value, type_id FROM record_values
    \\        WHERE record = NEW.id AND kind = 'ref' AND slot IN ('live', 'pending'));
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS record_pointers_holder_restored AFTER UPDATE OF status ON records
    \\WHEN NEW.status <> 'trashed' AND OLD.status = 'trashed' BEGIN
    \\    INSERT INTO record_pointers (target, type_id, holders)
    \\        SELECT DISTINCT value, type_id, 0 FROM record_values
    \\        WHERE record = NEW.id AND kind = 'ref' AND slot IN ('live', 'pending')
    \\        ON CONFLICT (target, type_id) DO NOTHING;
    \\    UPDATE record_pointers SET holders = holders + 1 WHERE (target, type_id) IN (
    \\        SELECT value, type_id FROM record_values
    \\        WHERE record = NEW.id AND kind = 'ref' AND slot IN ('live', 'pending'));
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS record_pointers_holder_gone BEFORE DELETE ON records BEGIN
    \\    DELETE FROM record_values WHERE record = OLD.id AND kind = 'ref';
    \\END;
    \\
    \\-- What a target is changed: its cases are worked out again.
    \\CREATE TRIGGER IF NOT EXISTS health_record_made AFTER INSERT ON records BEGIN
    \\    UPDATE record_pointers SET holders = holders WHERE target = NEW.id;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS health_record_gone AFTER DELETE ON records BEGIN
    \\    UPDATE record_pointers SET holders = holders WHERE target = OLD.id;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS health_record_changed
    \\AFTER UPDATE OF id, type_id, status ON records
    \\WHEN OLD.id <> NEW.id OR OLD.type_id <> NEW.type_id
    \\    OR (OLD.status = 'trashed') <> (NEW.status = 'trashed') BEGIN
    \\    UPDATE record_pointers SET holders = holders WHERE target IN (OLD.id, NEW.id);
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS health_term_made AFTER INSERT ON terms BEGIN
    \\    UPDATE record_pointers SET holders = holders WHERE target = NEW.id;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS health_term_gone AFTER DELETE ON terms BEGIN
    \\    UPDATE record_pointers SET holders = holders WHERE target = OLD.id;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS health_term_changed AFTER UPDATE OF id, status ON terms
    \\WHEN OLD.id <> NEW.id OR (OLD.status = 'trashed') <> (NEW.status = 'trashed') BEGIN
    \\    UPDATE record_pointers SET holders = holders WHERE target IN (OLD.id, NEW.id);
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS health_user_made AFTER INSERT ON users BEGIN
    \\    UPDATE record_pointers SET holders = holders WHERE target = NEW.id;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS health_user_gone AFTER DELETE ON users BEGIN
    \\    UPDATE record_pointers SET holders = holders WHERE target = OLD.id;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS health_kept_made AFTER INSERT ON health_kept BEGIN
    \\    UPDATE record_pointers SET holders = holders WHERE target = NEW.target;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS health_kept_changed AFTER UPDATE ON health_kept BEGIN
    \\    UPDATE record_pointers SET holders = holders WHERE target IN (OLD.target, NEW.target);
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS health_kept_gone AFTER DELETE ON health_kept BEGIN
    \\    UPDATE record_pointers SET holders = holders WHERE target = OLD.target;
    \\END;
    \\
    \\-- Where a type lives or who it is shared with changed: the types apart from it are worked
    \\-- out again, and the cases of the records it is about. Media is open to every app.
    \\CREATE TRIGGER IF NOT EXISTS type_unshared_made AFTER INSERT ON content_types BEGIN
    \\    INSERT INTO type_unshared (holder, target, app)
    \\        SELECT h.id, t.id, coalesce(h.definition ->> '$.app', '')
    \\        FROM content_types h JOIN content_types t
    \\        WHERE NEW.id IN (h.id, t.id) AND t.definition ->> '$.kind' IS NOT 'media'
    \\            AND NOT CASE WHEN coalesce(h.definition ->> '$.app', '') = ''
    \\                THEN coalesce(t.definition ->> '$.app', '') = ''
    \\                ELSE coalesce(t.definition ->> '$.app', '') = h.definition ->> '$.app'
    \\                    OR coalesce(t.definition ->> '$.shared.all',
    \\                        t.definition ->> '$.shared' IS NULL
    \\                            AND coalesce(t.definition ->> '$.app', '') = '')
    \\                    OR EXISTS (SELECT 1 FROM json_each(t.definition, '$.shared.apps')
    \\                        WHERE value = h.definition ->> '$.app') END;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS type_unshared_changed AFTER UPDATE OF definition ON content_types
    \\WHEN OLD.definition ->> '$.app' IS NOT NEW.definition ->> '$.app'
    \\    OR OLD.definition ->> '$.kind' IS NOT NEW.definition ->> '$.kind'
    \\    OR OLD.definition ->> '$.shared' IS NOT NEW.definition ->> '$.shared' BEGIN
    \\    DELETE FROM type_unshared WHERE holder = NEW.id;
    \\    DELETE FROM type_unshared WHERE target = NEW.id;
    \\    INSERT INTO type_unshared (holder, target, app)
    \\        SELECT h.id, t.id, coalesce(h.definition ->> '$.app', '')
    \\        FROM content_types h JOIN content_types t
    \\        WHERE NEW.id IN (h.id, t.id) AND t.definition ->> '$.kind' IS NOT 'media'
    \\            AND NOT CASE WHEN coalesce(h.definition ->> '$.app', '') = ''
    \\                THEN coalesce(t.definition ->> '$.app', '') = ''
    \\                ELSE coalesce(t.definition ->> '$.app', '') = h.definition ->> '$.app'
    \\                    OR coalesce(t.definition ->> '$.shared.all',
    \\                        t.definition ->> '$.shared' IS NULL
    \\                            AND coalesce(t.definition ->> '$.app', '') = '')
    \\                    OR EXISTS (SELECT 1 FROM json_each(t.definition, '$.shared.apps')
    \\                        WHERE value = h.definition ->> '$.app') END;
    \\    UPDATE record_pointers SET holders = holders WHERE type_id = NEW.id
    \\        OR target IN (SELECT id FROM records WHERE type_id = NEW.id);
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS type_unshared_gone AFTER DELETE ON content_types BEGIN
    \\    DELETE FROM type_unshared WHERE holder = OLD.id;
    \\    DELETE FROM type_unshared WHERE target = OLD.id;
    \\    UPDATE record_pointers SET holders = holders WHERE type_id = OLD.id;
    \\END;
;

/// The pointers counted and the sharing read; each row written again then works out its
/// target's cases.
const health_filled =
    \\INSERT INTO type_unshared (holder, target, app)
    \\    SELECT h.id, t.id, coalesce(h.definition ->> '$.app', '')
    \\    FROM content_types h JOIN content_types t
    \\    WHERE t.definition ->> '$.kind' IS NOT 'media'
    \\        AND NOT CASE WHEN coalesce(h.definition ->> '$.app', '') = ''
    \\            THEN coalesce(t.definition ->> '$.app', '') = ''
    \\            ELSE coalesce(t.definition ->> '$.app', '') = h.definition ->> '$.app'
    \\                OR coalesce(t.definition ->> '$.shared.all',
    \\                    t.definition ->> '$.shared' IS NULL
    \\                        AND coalesce(t.definition ->> '$.app', '') = '')
    \\                OR EXISTS (SELECT 1 FROM json_each(t.definition, '$.shared.apps')
    \\                    WHERE value = h.definition ->> '$.app') END;
    \\INSERT INTO record_pointers (target, type_id, holders)
    \\    SELECT v.value, v.type_id, count(DISTINCT v.record)
    \\    FROM record_values v JOIN records h ON h.id = v.record
    \\    WHERE v.kind = 'ref' AND v.slot IN ('live', 'pending') AND h.status <> 'trashed'
    \\    GROUP BY v.value, v.type_id;
    \\UPDATE record_pointers SET holders = holders;
;

/// How many internal records each collection holds, and each value of an indexed field, kept
/// by triggers (`schema.sql`) and counted once from the rows already there.
fn internal_record_counts(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    const counted = try db.schema.has_table(connection, "internal_record_counts");

    try connection.exec(internal_counts);

    if (counted) {
        return;
    }

    try connection.exec("INSERT INTO internal_record_counts " ++
        "(plugin, app, kind, field, value, n) " ++
        "SELECT plugin, app, kind, '', '', COUNT(*) FROM internal_records " ++
        "GROUP BY plugin, app, kind");
    try connection.exec("INSERT INTO internal_record_counts " ++
        "(plugin, app, kind, field, value, n) " ++
        "SELECT r.plugin, r.app, r.kind, v.field, v.value, COUNT(*) " ++
        "FROM internal_record_values v JOIN internal_records r ON r.id = v.record " ++
        "GROUP BY r.plugin, r.app, r.kind, v.field, v.value");
}

const internal_counts =
    \\-- How many records each collection holds (field ''), and how many hold each value of each
    \\-- indexed field: a count reads one row. Kept by triggers on every write.
    \\CREATE TABLE IF NOT EXISTS internal_record_counts (
    \\    plugin TEXT NOT NULL,
    \\    app    TEXT NOT NULL,
    \\    kind   TEXT NOT NULL,
    \\    field  TEXT NOT NULL,
    \\    value  TEXT NOT NULL,
    \\    n      INTEGER NOT NULL,
    \\    PRIMARY KEY (field, plugin, app, kind, value)
    \\) STRICT, WITHOUT ROWID;
    \\CREATE TRIGGER IF NOT EXISTS internal_record_counts_made
    \\AFTER INSERT ON internal_records BEGIN
    \\    INSERT INTO internal_record_counts (plugin, app, kind, field, value, n)
    \\        VALUES (NEW.plugin, NEW.app, NEW.kind, '', '', 1)
    \\        ON CONFLICT (plugin, app, kind, field, value) DO UPDATE SET n = n + 1;
    \\END;
    \\-- Its values go first, while it is still there to say whose they were.
    \\CREATE TRIGGER IF NOT EXISTS internal_record_counts_gone
    \\BEFORE DELETE ON internal_records BEGIN
    \\    DELETE FROM internal_record_values WHERE record = OLD.id;
    \\    UPDATE internal_record_counts SET n = n - 1 WHERE plugin = OLD.plugin AND app = OLD.app
    \\        AND kind = OLD.kind AND field = '' AND value = '';
    \\    DELETE FROM internal_record_counts WHERE plugin = OLD.plugin AND app = OLD.app
    \\        AND kind = OLD.kind AND field = '' AND value = '' AND n = 0;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS internal_record_counts_value_made
    \\AFTER INSERT ON internal_record_values BEGIN
    \\    INSERT INTO internal_record_counts (plugin, app, kind, field, value, n)
    \\        SELECT plugin, app, kind, NEW.field, NEW.value, 1 FROM internal_records
    \\        WHERE id = NEW.record
    \\        ON CONFLICT (plugin, app, kind, field, value) DO UPDATE SET n = n + 1;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS internal_record_counts_value_gone
    \\AFTER DELETE ON internal_record_values BEGIN
    \\    UPDATE internal_record_counts SET n = n - 1 WHERE field = OLD.field AND value = OLD.value
    \\        AND (plugin, app, kind) = (SELECT plugin, app, kind FROM internal_records
    \\            WHERE id = OLD.record);
    \\    DELETE FROM internal_record_counts WHERE field = OLD.field AND value = OLD.value AND n = 0
    \\        AND (plugin, app, kind) = (SELECT plugin, app, kind FROM internal_records
    \\            WHERE id = OLD.record);
    \\END;
;

/// What the media library counts each file under, kept by triggers (`schema.sql`); touching
/// each file there is works its rows out once.
fn media_facets(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    const counted = try db.schema.has_table(connection, "media_facets");

    try connection.exec(media_tables);

    if (!counted) {
        try connection.exec("UPDATE media SET record = record");
    }
}

const media_tables =
    \\-- What the media library counts each file under: all files, the month it was made in, no
    \\-- folder, not looked at yet, each folder and tag. A file's rows are worked out again by
    \\-- `media_facets_again`, whatever about it changed; every other trigger only touches it.
    \\CREATE TABLE IF NOT EXISTS media_facets (
    \\    record  TEXT NOT NULL,
    \\    part    TEXT NOT NULL,
    \\    value   TEXT NOT NULL,
    \\    type_id TEXT NOT NULL,
    \\    private INTEGER NOT NULL,
    \\    PRIMARY KEY (record, part, value)
    \\) STRICT, WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS media_counts (
    \\    type_id TEXT NOT NULL,
    \\    part    TEXT NOT NULL,
    \\    value   TEXT NOT NULL,
    \\    private INTEGER NOT NULL,
    \\    n       INTEGER NOT NULL,
    \\    PRIMARY KEY (type_id, part, value, private)
    \\) STRICT, WITHOUT ROWID;
    \\CREATE TRIGGER IF NOT EXISTS media_counts_made AFTER INSERT ON media_facets BEGIN
    \\    INSERT INTO media_counts (type_id, part, value, private, n)
    \\        VALUES (NEW.type_id, NEW.part, NEW.value, NEW.private, 1)
    \\        ON CONFLICT (type_id, part, value, private) DO UPDATE SET n = n + 1;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS media_counts_gone AFTER DELETE ON media_facets BEGIN
    \\    UPDATE media_counts SET n = n - 1 WHERE type_id = OLD.type_id AND part = OLD.part
    \\        AND value = OLD.value AND private = OLD.private;
    \\    DELETE FROM media_counts WHERE type_id = OLD.type_id AND part = OLD.part
    \\        AND value = OLD.value AND private = OLD.private AND n = 0;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS media_facets_again
    \\AFTER UPDATE OF record, created_at, unreviewed, private ON media BEGIN
    \\    DELETE FROM media_facets WHERE record = NEW.record;
    \\    INSERT INTO media_facets (record, part, value, type_id, private)
    \\        SELECT r.id, f.part, f.value, r.type_id, NEW.private FROM records r JOIN (
    \\            SELECT 'all' AS part, '' AS value
    \\            UNION ALL SELECT 'month', strftime('%Y-%m', NEW.created_at / 1000, 'unixepoch')
    \\            UNION ALL SELECT 'unreviewed', '' WHERE NEW.unreviewed = 1
    \\            UNION ALL SELECT 'unsorted', '' WHERE NOT EXISTS (SELECT 1 FROM record_terms
    \\                WHERE record = NEW.record AND slot = 'live' AND field = 'media_folders')
    \\            UNION ALL SELECT field, term FROM record_terms WHERE record = NEW.record
    \\                AND slot = 'live' AND field IN ('media_folders', 'media_tags')
    \\        ) f WHERE r.id = NEW.record AND r.status <> 'trashed';
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS media_facets_made AFTER INSERT ON media BEGIN
    \\    UPDATE media SET record = record WHERE record = NEW.record;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS media_facets_gone AFTER DELETE ON media BEGIN
    \\    DELETE FROM media_facets WHERE record = OLD.record;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS media_facets_record_moved
    \\AFTER UPDATE OF status, type_id ON records
    \\WHEN (OLD.status = 'trashed') <> (NEW.status = 'trashed') OR OLD.type_id <> NEW.type_id BEGIN
    \\    UPDATE media SET record = record WHERE record = NEW.id;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS media_facets_filed AFTER INSERT ON record_terms
    \\WHEN NEW.slot = 'live' AND NEW.field IN ('media_folders', 'media_tags') BEGIN
    \\    UPDATE media SET record = record WHERE record = NEW.record;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS media_facets_unfiled AFTER DELETE ON record_terms
    \\WHEN OLD.slot = 'live' AND OLD.field IN ('media_folders', 'media_tags') BEGIN
    \\    UPDATE media SET record = record WHERE record = OLD.record;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS media_facets_refiled AFTER UPDATE ON record_terms
    \\WHEN (OLD.slot = 'live' OR NEW.slot = 'live')
    \\    AND NEW.field IN ('media_folders', 'media_tags') BEGIN
    \\    UPDATE media SET record = record WHERE record IN (OLD.record, NEW.record);
    \\END;
;

/// Accounts in order, how many each type has, and the ones of no type, kept by triggers
/// (`schema.sql`) and counted once from the accounts there are.
fn accounts_by_type(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    const counted = try db.schema.has_table(connection, "user_type_counts");

    try connection.exec(account_tables);

    if (counted) {
        return;
    }

    try connection.exec("INSERT INTO user_type_counts (user_type, n) " ++
        "SELECT user_type, COUNT(*) FROM user_types GROUP BY user_type");
    try connection.exec("INSERT INTO users_of_no_type (user_id) SELECT id FROM users " ++
        "WHERE NOT EXISTS (SELECT 1 FROM user_types WHERE user_id = users.id)");
}

const account_tables =
    \\-- Accounts in the order a page lists them, and how many each type of user has; the accounts
    \\-- of no type, who are staff, in a table of their own: found without going through every
    \\-- customer. Kept by triggers.
    \\CREATE INDEX IF NOT EXISTS users_created ON users(created_at, email);
    \\CREATE TABLE IF NOT EXISTS user_type_counts (
    \\    user_type TEXT PRIMARY KEY,
    \\    n         INTEGER NOT NULL
    \\) STRICT, WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS users_of_no_type (
    \\    user_id TEXT PRIMARY KEY
    \\) STRICT, WITHOUT ROWID;
    \\CREATE TRIGGER IF NOT EXISTS users_of_no_type_made AFTER INSERT ON users BEGIN
    \\    INSERT INTO users_of_no_type (user_id) VALUES (NEW.id) ON CONFLICT (user_id) DO NOTHING;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS users_of_no_type_gone AFTER DELETE ON users BEGIN
    \\    DELETE FROM users_of_no_type WHERE user_id = OLD.id;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS user_types_made AFTER INSERT ON user_types BEGIN
    \\    INSERT INTO user_type_counts (user_type, n) VALUES (NEW.user_type, 1)
    \\        ON CONFLICT (user_type) DO UPDATE SET n = n + 1;
    \\    DELETE FROM users_of_no_type WHERE user_id = NEW.user_id;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS user_types_gone AFTER DELETE ON user_types BEGIN
    \\    UPDATE user_type_counts SET n = n - 1 WHERE user_type = OLD.user_type;
    \\    INSERT INTO users_of_no_type (user_id) SELECT id FROM users WHERE id = OLD.user_id
    \\        AND NOT EXISTS (SELECT 1 FROM user_types WHERE user_id = OLD.user_id)
    \\        ON CONFLICT (user_id) DO NOTHING;
    \\END;
;

/// Every single value of an internal record in order, kept by triggers (`schema.sql`);
/// each record there is works out its own once, as a change of its document would.
fn internal_fields(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    const filled = try db.schema.has_table(connection, "internal_record_fields");

    try connection.exec(internal_tables);

    if (!filled) {
        try connection.exec(internal_filled);
    }
}

/// Nothing is added up until a plugin asks.
const internal_sums =
    \\-- Whole numbers of a collection's records added up, kept from the first time a plugin asks
    \\-- for one (`internal_sums`: which number, by its path, of all its records or of those
    \\-- holding each value of an indexed field): a sum reads one row. A total is kept in two
    \\-- parts, `high` times 2^32 and `low`, so no number added runs over.
    \\CREATE TABLE IF NOT EXISTS internal_sums (
    \\    plugin TEXT NOT NULL,
    \\    app    TEXT NOT NULL,
    \\    kind   TEXT NOT NULL,
    \\    field  TEXT NOT NULL,
    \\    path   TEXT NOT NULL,
    \\    PRIMARY KEY (plugin, app, kind, field, path)
    \\) STRICT, WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS internal_sum_totals (
    \\    plugin TEXT NOT NULL,
    \\    app    TEXT NOT NULL,
    \\    kind   TEXT NOT NULL,
    \\    field  TEXT NOT NULL,
    \\    path   TEXT NOT NULL,
    \\    value  TEXT NOT NULL,
    \\    high   INTEGER NOT NULL,
    \\    low    INTEGER NOT NULL,
    \\    PRIMARY KEY (plugin, app, kind, field, path, value)
    \\) STRICT, WITHOUT ROWID;
    \\CREATE TRIGGER IF NOT EXISTS internal_sums_asked AFTER INSERT ON internal_sums BEGIN
    \\    INSERT INTO internal_sum_totals (plugin, app, kind, field, path, value, high, low)
    \\        SELECT NEW.plugin, NEW.app, NEW.kind, NEW.field, NEW.path, held,
    \\            SUM(number >> 32), SUM(number & 4294967295) FROM (
    \\            SELECT '' AS held, json_extract(document, NEW.path) AS number
    \\                FROM internal_records WHERE NEW.field = '' AND plugin = NEW.plugin
    \\                AND app = NEW.app AND kind = NEW.kind
    \\                AND json_type(document, NEW.path) = 'integer'
    \\            UNION ALL SELECT v.value, json_extract(r.document, NEW.path)
    \\                FROM internal_records r JOIN internal_record_values v ON v.record = r.id
    \\                WHERE NEW.field <> '' AND r.plugin = NEW.plugin AND r.app = NEW.app
    \\                AND r.kind = NEW.kind AND v.field = NEW.field
    \\                AND json_type(r.document, NEW.path) = 'integer') GROUP BY held;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS internal_sums_record_made AFTER INSERT ON internal_records BEGIN
    \\    INSERT INTO internal_sum_totals (plugin, app, kind, field, path, value, high, low)
    \\        SELECT s.plugin, s.app, s.kind, '', s.path, '',
    \\            json_extract(NEW.document, s.path) >> 32,
    \\            json_extract(NEW.document, s.path) & 4294967295
    \\        FROM internal_sums s WHERE s.plugin = NEW.plugin AND s.app = NEW.app
    \\        AND s.kind = NEW.kind AND s.field = ''
    \\        AND json_type(NEW.document, s.path) = 'integer'
    \\        ON CONFLICT (plugin, app, kind, field, path, value)
    \\        DO UPDATE SET high = high + excluded.high, low = low + excluded.low;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS internal_sums_record_gone AFTER DELETE ON internal_records BEGIN
    \\    UPDATE internal_sum_totals
    \\        SET high = high - (json_extract(OLD.document, path) >> 32),
    \\            low = low - (json_extract(OLD.document, path) & 4294967295)
    \\        WHERE plugin = OLD.plugin AND app = OLD.app AND kind = OLD.kind AND field = ''
    \\        AND json_type(OLD.document, path) = 'integer';
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS internal_sums_changed
    \\AFTER UPDATE OF document ON internal_records
    \\WHEN OLD.document <> NEW.document AND EXISTS (SELECT 1 FROM internal_sums
    \\    WHERE plugin = NEW.plugin AND app = NEW.app AND kind = NEW.kind) BEGIN
    \\    INSERT INTO internal_sum_totals (plugin, app, kind, field, path, value, high, low)
    \\        SELECT s.plugin, s.app, s.kind, s.field, s.path, ifnull(v.value, ''),
    \\            CASE json_type(NEW.document, s.path) WHEN 'integer'
    \\                THEN json_extract(NEW.document, s.path) >> 32 ELSE 0 END
    \\            - CASE json_type(OLD.document, s.path) WHEN 'integer'
    \\                THEN json_extract(OLD.document, s.path) >> 32 ELSE 0 END,
    \\            CASE json_type(NEW.document, s.path) WHEN 'integer'
    \\                THEN json_extract(NEW.document, s.path) & 4294967295 ELSE 0 END
    \\            - CASE json_type(OLD.document, s.path) WHEN 'integer'
    \\                THEN json_extract(OLD.document, s.path) & 4294967295 ELSE 0 END
    \\        FROM internal_sums s
    \\        LEFT JOIN internal_record_values v ON v.record = NEW.id AND v.field = s.field
    \\        WHERE s.plugin = NEW.plugin AND s.app = NEW.app AND s.kind = NEW.kind
    \\        AND (s.field = '' OR v.value IS NOT NULL)
    \\        ON CONFLICT (plugin, app, kind, field, path, value)
    \\        DO UPDATE SET high = high + excluded.high, low = low + excluded.low;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS internal_sums_value_made
    \\AFTER INSERT ON internal_record_values BEGIN
    \\    INSERT INTO internal_sum_totals (plugin, app, kind, field, path, value, high, low)
    \\        SELECT s.plugin, s.app, s.kind, s.field, s.path, NEW.value,
    \\            json_extract(r.document, s.path) >> 32,
    \\            json_extract(r.document, s.path) & 4294967295
    \\        FROM internal_records r CROSS JOIN internal_sums s ON s.plugin = r.plugin
    \\            AND s.app = r.app AND s.kind = r.kind AND s.field = NEW.field
    \\        WHERE r.id = NEW.record AND json_type(r.document, s.path) = 'integer'
    \\        ON CONFLICT (plugin, app, kind, field, path, value)
    \\        DO UPDATE SET high = high + excluded.high, low = low + excluded.low;
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS internal_sums_value_gone
    \\AFTER DELETE ON internal_record_values BEGIN
    \\    INSERT INTO internal_sum_totals (plugin, app, kind, field, path, value, high, low)
    \\        SELECT s.plugin, s.app, s.kind, s.field, s.path, OLD.value,
    \\            -(json_extract(r.document, s.path) >> 32),
    \\            -(json_extract(r.document, s.path) & 4294967295)
    \\        FROM internal_records r CROSS JOIN internal_sums s ON s.plugin = r.plugin
    \\            AND s.app = r.app AND s.kind = r.kind AND s.field = OLD.field
    \\        WHERE r.id = OLD.record AND json_type(r.document, s.path) = 'integer'
    \\        ON CONFLICT (plugin, app, kind, field, path, value)
    \\        DO UPDATE SET high = high + excluded.high, low = low + excluded.low;
    \\    DELETE FROM internal_sum_totals WHERE (plugin, app, kind, field, path, value) IN (
    \\        SELECT s.plugin, s.app, s.kind, s.field, s.path, OLD.value
    \\        FROM internal_records r CROSS JOIN internal_sums s ON s.plugin = r.plugin
    \\            AND s.app = r.app AND s.kind = r.kind AND s.field = OLD.field
    \\        WHERE r.id = OLD.record) AND high = 0 AND low = 0;
    \\END;
;

const internal_filled =
    \\INSERT INTO internal_record_fields (plugin, app, kind, field, rank, value, record)
    \\    SELECT r.plugin, r.app, r.kind, j.key,
    \\        CASE j.type WHEN 'text' THEN 1 WHEN 'true' THEN 2 WHEN 'false' THEN 2 ELSE 0 END,
    \\        j.atom, r.id FROM internal_records r, json_each(r.document) j
    \\    WHERE j.type IN ('integer', 'real', 'true', 'false')
    \\        OR (j.type = 'text' AND length(j.atom) <= 256)
    \\    ON CONFLICT DO NOTHING;
    \\INSERT INTO internal_field_counts (plugin, app, kind, field, long, n)
    \\    SELECT r.plugin, r.app, r.kind, j.key, j.type = 'text' AND length(j.atom) > 256, COUNT(*)
    \\    FROM internal_records r, json_each(r.document) j
    \\    WHERE j.type IN ('integer', 'real', 'true', 'false', 'text') GROUP BY 1, 2, 3, 4, 5;
    \\INSERT INTO internal_record_empties (plugin, app, kind, field, record)
    \\    SELECT c.plugin, c.app, c.kind, c.field, r.id
    \\    FROM (SELECT DISTINCT plugin, app, kind, field FROM internal_field_counts) c
    \\    JOIN internal_records r ON r.plugin = c.plugin AND r.app = c.app AND r.kind = c.kind
    \\    WHERE NOT EXISTS (SELECT 1 FROM json_each(r.document) j WHERE j.key = c.field
    \\        AND j.type IN ('integer', 'real', 'true', 'false', 'text'))
    \\    ORDER BY 1, 2, 3, 4, 5;
;

const internal_tables =
    \\-- Every single value an internal record holds at the top of its document, in the order a
    \\-- query gives them (`rank`: a number, a text, a yes or no): what a plugin's query finds and
    \\-- orders its records by without reading them. A text longer than 256 characters is only
    \\-- counted. Kept by triggers on every write.
    \\CREATE TABLE IF NOT EXISTS internal_record_fields (
    \\    plugin TEXT NOT NULL,
    \\    app    TEXT NOT NULL,
    \\    kind   TEXT NOT NULL,
    \\    field  TEXT NOT NULL,
    \\    rank   INTEGER NOT NULL,
    \\    value  ANY NOT NULL,
    \\    record TEXT NOT NULL,
    \\    PRIMARY KEY (plugin, app, kind, field, rank, value, record)
    \\) STRICT, WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS internal_field_counts (
    \\    plugin TEXT NOT NULL,
    \\    app    TEXT NOT NULL,
    \\    kind   TEXT NOT NULL,
    \\    field  TEXT NOT NULL,
    \\    long   INTEGER NOT NULL,
    \\    n      INTEGER NOT NULL,
    \\    PRIMARY KEY (plugin, app, kind, field, long)
    \\) STRICT, WITHOUT ROWID;
    \\-- The records without a single value in a field some record of their collection has had one
    \\-- in: an order by the field reads the ones without it here. Kept by the same triggers.
    \\CREATE TABLE IF NOT EXISTS internal_record_empties (
    \\    plugin TEXT NOT NULL,
    \\    app    TEXT NOT NULL,
    \\    kind   TEXT NOT NULL,
    \\    field  TEXT NOT NULL,
    \\    record TEXT NOT NULL,
    \\    PRIMARY KEY (plugin, app, kind, field, record)
    \\) STRICT, WITHOUT ROWID;
    \\-- A collection's records by when they were made, as a query reads it (its text).
    \\CREATE INDEX IF NOT EXISTS internal_records_created ON internal_records(plugin, app, kind,
    \\    created_at / 1000, created_at % 1000 = 0, created_at % 1000, id);
    \\CREATE TRIGGER IF NOT EXISTS internal_fields_made AFTER INSERT ON internal_records BEGIN
    \\    -- A field's first value: every record of the collection is without it until now.
    \\    INSERT INTO internal_record_empties (plugin, app, kind, field, record)
    \\        SELECT r.plugin, r.app, r.kind, j.key, r.id
    \\        FROM json_each(NEW.document) j CROSS JOIN internal_records r
    \\            ON r.plugin = NEW.plugin AND r.app = NEW.app AND r.kind = NEW.kind
    \\        WHERE j.type IN ('integer', 'real', 'true', 'false', 'text') AND r.id <> NEW.id
    \\        AND NOT EXISTS (SELECT 1 FROM internal_field_counts WHERE plugin = NEW.plugin
    \\            AND app = NEW.app AND kind = NEW.kind AND field = j.key);
    \\    INSERT INTO internal_record_fields (plugin, app, kind, field, rank, value, record)
    \\        SELECT NEW.plugin, NEW.app, NEW.kind, key,
    \\            CASE type WHEN 'text' THEN 1 WHEN 'true' THEN 2 WHEN 'false' THEN 2 ELSE 0 END,
    \\            atom, NEW.id FROM json_each(NEW.document)
    \\        WHERE type IN ('integer', 'real', 'true', 'false')
    \\            OR (type = 'text' AND length(atom) <= 256)
    \\        ON CONFLICT DO NOTHING;
    \\    INSERT INTO internal_field_counts (plugin, app, kind, field, long, n)
    \\        SELECT NEW.plugin, NEW.app, NEW.kind, key, type = 'text' AND length(atom) > 256, 1
    \\        FROM json_each(NEW.document)
    \\        WHERE type IN ('integer', 'real', 'true', 'false', 'text')
    \\        ON CONFLICT (plugin, app, kind, field, long) DO UPDATE SET n = n + 1;
    \\    INSERT INTO internal_record_empties (plugin, app, kind, field, record)
    \\        SELECT DISTINCT plugin, app, kind, field, NEW.id FROM internal_field_counts
    \\        WHERE plugin = NEW.plugin AND app = NEW.app AND kind = NEW.kind
    \\        AND field NOT IN (SELECT key FROM json_each(NEW.document) WHERE type IN
    \\            ('integer', 'real', 'true', 'false', 'text'));
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS internal_fields_gone AFTER DELETE ON internal_records BEGIN
    \\    DELETE FROM internal_record_fields
    \\        WHERE (plugin, app, kind, field, rank, value, record) IN (
    \\        SELECT OLD.plugin, OLD.app, OLD.kind, key,
    \\            CASE type WHEN 'text' THEN 1 WHEN 'true' THEN 2 WHEN 'false' THEN 2 ELSE 0 END,
    \\            atom, OLD.id FROM json_each(OLD.document)
    \\        WHERE type IN ('integer', 'real', 'true', 'false')
    \\            OR (type = 'text' AND length(atom) <= 256));
    \\    UPDATE internal_field_counts SET n = n - 1
    \\        WHERE (plugin, app, kind, field, long) IN (
    \\        SELECT OLD.plugin, OLD.app, OLD.kind, key, type = 'text' AND length(atom) > 256
    \\        FROM json_each(OLD.document)
    \\        WHERE type IN ('integer', 'real', 'true', 'false', 'text'));
    \\    DELETE FROM internal_record_empties WHERE plugin = OLD.plugin AND app = OLD.app
    \\        AND kind = OLD.kind AND record = OLD.id AND field IN (SELECT field
    \\            FROM internal_field_counts WHERE plugin = OLD.plugin AND app = OLD.app
    \\            AND kind = OLD.kind);
    \\END;
    \\CREATE TRIGGER IF NOT EXISTS internal_fields_changed
    \\AFTER UPDATE OF document ON internal_records
    \\WHEN OLD.document <> NEW.document BEGIN
    \\    -- A field's first value: every record of the collection is without it until now.
    \\    INSERT INTO internal_record_empties (plugin, app, kind, field, record)
    \\        SELECT r.plugin, r.app, r.kind, j.key, r.id
    \\        FROM json_each(NEW.document) j CROSS JOIN internal_records r
    \\            ON r.plugin = NEW.plugin AND r.app = NEW.app AND r.kind = NEW.kind
    \\        WHERE j.type IN ('integer', 'real', 'true', 'false', 'text') AND r.id <> NEW.id
    \\        AND NOT EXISTS (SELECT 1 FROM internal_field_counts WHERE plugin = NEW.plugin
    \\            AND app = NEW.app AND kind = NEW.kind AND field = j.key);
    \\    DELETE FROM internal_record_fields
    \\        WHERE (plugin, app, kind, field, rank, value, record) IN (
    \\        SELECT OLD.plugin, OLD.app, OLD.kind, key,
    \\            CASE type WHEN 'text' THEN 1 WHEN 'true' THEN 2 WHEN 'false' THEN 2 ELSE 0 END,
    \\            atom, OLD.id FROM json_each(OLD.document)
    \\        WHERE type IN ('integer', 'real', 'true', 'false')
    \\            OR (type = 'text' AND length(atom) <= 256));
    \\    UPDATE internal_field_counts SET n = n - 1
    \\        WHERE (plugin, app, kind, field, long) IN (
    \\        SELECT OLD.plugin, OLD.app, OLD.kind, key, type = 'text' AND length(atom) > 256
    \\        FROM json_each(OLD.document)
    \\        WHERE type IN ('integer', 'real', 'true', 'false', 'text'));
    \\    INSERT INTO internal_record_fields (plugin, app, kind, field, rank, value, record)
    \\        SELECT NEW.plugin, NEW.app, NEW.kind, key,
    \\            CASE type WHEN 'text' THEN 1 WHEN 'true' THEN 2 WHEN 'false' THEN 2 ELSE 0 END,
    \\            atom, NEW.id FROM json_each(NEW.document)
    \\        WHERE type IN ('integer', 'real', 'true', 'false')
    \\            OR (type = 'text' AND length(atom) <= 256)
    \\        ON CONFLICT DO NOTHING;
    \\    INSERT INTO internal_field_counts (plugin, app, kind, field, long, n)
    \\        SELECT NEW.plugin, NEW.app, NEW.kind, key, type = 'text' AND length(atom) > 256, 1
    \\        FROM json_each(NEW.document)
    \\        WHERE type IN ('integer', 'real', 'true', 'false', 'text')
    \\        ON CONFLICT (plugin, app, kind, field, long) DO UPDATE SET n = n + 1;
    \\    DELETE FROM internal_record_empties WHERE plugin = NEW.plugin AND app = NEW.app
    \\        AND kind = NEW.kind AND record = NEW.id AND field IN (
    \\            SELECT key FROM json_each(NEW.document) WHERE type IN
    \\            ('integer', 'real', 'true', 'false', 'text'));
    \\    INSERT INTO internal_record_empties (plugin, app, kind, field, record)
    \\        SELECT NEW.plugin, NEW.app, NEW.kind, key, NEW.id FROM json_each(OLD.document)
    \\        WHERE type IN ('integer', 'real', 'true', 'false', 'text')
    \\        AND key NOT IN (SELECT key FROM json_each(NEW.document) WHERE type IN
    \\            ('integer', 'real', 'true', 'false', 'text'));
    \\END;
;
