const std = @import("std");
const db = @import("../../db.zig");

pub const one_way = false;

/// Types' default access as rows, a generation raised on every schema write, activity units
/// as rows and an index on references: reads that never parse JSON per row.
pub fn up(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);

    try type_access(connection);
    try schema_generation(connection);
    try activity_units(connection);
    try record_links(connection);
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
