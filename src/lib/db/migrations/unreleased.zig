const std = @import("std");
const db = @import("../../db.zig");

pub const one_way = false;

/// Types' default access as rows, a generation raised on every schema write, activity units
/// as rows and an index on references: reads that never parse JSON per row. Each type's
/// records and live values counted, and its records indexed in id, created and updated
/// order: a page in any order costs the same however many records the type has.
pub fn up(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    try type_access(connection);
    try schema_generation(connection);
    try activity_units(connection);
    try record_links(connection);
    try record_counts(connection);
    try records_in_order(connection);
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

    try connection.exec(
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
        \\CREATE TRIGGER IF NOT EXISTS record_counts_record_made AFTER INSERT ON records BEGIN
        \\    INSERT INTO record_counts (type_id, field, n) VALUES (NEW.type_id, '', 1)
        \\        ON CONFLICT (type_id, field) DO UPDATE SET n = n + 1;
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS record_counts_record_gone AFTER DELETE ON records BEGIN
        \\    UPDATE record_counts SET n = n - 1 WHERE type_id = OLD.type_id AND field = '';
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS record_counts_record_retyped
        \\AFTER UPDATE OF type_id ON records WHEN OLD.type_id <> NEW.type_id BEGIN
        \\    UPDATE record_counts SET n = n - 1 WHERE type_id = OLD.type_id AND field = '';
        \\    INSERT INTO record_counts (type_id, field, n) VALUES (NEW.type_id, '', 1)
        \\        ON CONFLICT (type_id, field) DO UPDATE SET n = n + 1;
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS record_counts_value_made AFTER INSERT ON record_values
        \\WHEN NEW.slot = 'live' AND NEW.ordinal = 0 AND NEW.kind NOT IN ('ref', 'long')
        \\    AND instr(NEW.field, '.') = 0 BEGIN
        \\    INSERT INTO record_counts (type_id, field, n) VALUES (NEW.type_id, NEW.field, 1)
        \\        ON CONFLICT (type_id, field) DO UPDATE SET n = n + 1;
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS record_counts_value_gone AFTER DELETE ON record_values
        \\WHEN OLD.slot = 'live' AND OLD.ordinal = 0 AND OLD.kind NOT IN ('ref', 'long')
        \\    AND instr(OLD.field, '.') = 0 BEGIN
        \\    UPDATE record_counts SET n = n - 1 WHERE type_id = OLD.type_id AND field = OLD.field;
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS record_counts_value_moved AFTER UPDATE ON record_values
        \\WHEN (OLD.slot = 'live' AND OLD.ordinal = 0)
        \\    OR (NEW.slot = 'live' AND NEW.ordinal = 0) BEGIN
        \\    UPDATE record_counts SET n = n - 1 WHERE OLD.slot = 'live' AND OLD.ordinal = 0
        \\        AND OLD.kind NOT IN ('ref', 'long') AND instr(OLD.field, '.') = 0
        \\        AND type_id = OLD.type_id AND field = OLD.field;
        \\    INSERT INTO record_counts (type_id, field, n)
        \\        SELECT NEW.type_id, NEW.field, 1 WHERE NEW.slot = 'live' AND NEW.ordinal = 0
        \\        AND NEW.kind NOT IN ('ref', 'long') AND instr(NEW.field, '.') = 0
        \\        ON CONFLICT (type_id, field) DO UPDATE SET n = n + 1;
        \\END;
    );

    if (counted) {
        return;
    }

    try connection.exec("INSERT INTO record_counts (type_id, field, n) " ++
        "SELECT type_id, '', COUNT(*) FROM records GROUP BY type_id");
    try connection.exec("INSERT INTO record_counts (type_id, field, n) " ++
        "SELECT type_id, field, COUNT(*) FROM record_values " ++
        "WHERE slot = 'live' AND ordinal = 0 AND kind NOT IN ('ref', 'long') " ++
        "AND instr(field, '.') = 0 GROUP BY type_id, field");
}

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
