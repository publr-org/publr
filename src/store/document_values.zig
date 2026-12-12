//! A values table (`record_values`, `term_values`) and its search index: one row per field
//! value per slot. What a document becomes in rows, and back, is `model/document.zig`;
//! this file only stores, promotes, looks up and deletes them.

const std = @import("std");
const db = @import("../lib/db.zig");
const field = @import("../model/field.zig");
const kinds = @import("../model/kinds.zig");
const document = @import("../model/document.zig");
const tables_module = @import("tables.zig");
const sealed_value = @import("../model/sealed_value.zig");

const Def = field.Def;
const Value = std.json.Value;
const Row = document.Row;
const Stored = document.Stored;
const rows_max = document.rows_max;
/// Rows most documents fit in: what a read of many records lays out for each before it
/// reads them.
const rows_expected: u32 = 16;

pub const Error = db.Error || error{Invalid};

/// The slot of the document everyone reads; other slots (`pending`, a plugin's own) are
/// copies edited aside and never indexed.
pub const live = "live";
pub const pending = "pending";
pub const slot_len_max: u32 = 64;

pub const Referrer = struct {
    record_id: []const u8,
    field: []const u8,
};
pub const Slots = enum { live, editing };
/// A pointer a document holds (live or pending) at one that is gone, in the trash, or of
/// another type: what Health works through.
pub const Link = struct {
    holder: []const u8,
    holder_type: []const u8,
    field: []const u8,
    target: []const u8,
    /// Empty when the target is gone for good.
    target_type: []const u8,
    target_status: []const u8,
};
pub const links_max: u32 = 10_000;

/// Health's cases: open, and kept as they are.
pub const HealthCounts = struct {
    open: u32,
    kept: u32,
};
/// Where a reading of the suspect links stands: after this target, holder and field. The
/// empty key is before every link.
pub const LinkKey = struct {
    target: []const u8 = "",
    holder: []const u8 = "",
    field: []const u8 = "",
};
/// A type in a vault: every value it writes sealed with `key`, but for the fields kept plain
/// (its title, its slug) and references (ids, which links between records need). Sealed
/// values are not in the search index.
pub const Sealing = struct {
    key: sealed_value.Key,
    arena: std.mem.Allocator,
    /// Top-level fields kept as they are (a whole type in a vault).
    plain: []const []const u8 = &.{},
    /// When any: only these top-level fields are sealed (fields `.encrypted` on their own).
    only: []const []const u8 = &.{},
    /// Top-level fields whose single value also keeps its fingerprint (`.lookup`).
    lookups: []const []const u8 = &.{},

    /// Whether a row of `field` (a path: `seo.title`, `faq@1.question`) in `column` is sealed.
    pub fn seals(sealing: *const Sealing, field_path: []const u8, column: field.Column) bool {
        std.debug.assert(field_path.len > 0);

        if (column == .ref) {
            return false;
        }

        const top = top_of(field_path);

        if (sealing.only.len > 0) {
            return named(sealing.only, top);
        }

        return !named(sealing.plain, top);
    }

    /// Whether the row (sealed) is a field's whole value whose fingerprint is kept too.
    pub fn looks_up(sealing: *const Sealing, field_path: []const u8) bool {
        std.debug.assert(field_path.len > 0);

        return std.mem.eql(u8, top_of(field_path), field_path) and
            named(sealing.lookups, field_path);
    }
};

fn top_of(field_path: []const u8) []const u8 {
    std.debug.assert(field_path.len > 0);

    return field_path[0 .. std.mem.indexOfAny(u8, field_path, ".@") orelse field_path.len];
}

fn named(names: []const []const u8, name: []const u8) bool {
    std.debug.assert(name.len > 0);

    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) {
            return true;
        }
    }

    return false;
}

/// Where a sealed value lives, as its sealing is bound to: the record, the field's path, its
/// place in a list. The slot is not in it: promoting pending to live moves sealed rows as
/// they are.
pub fn sealing_context(
    arena: std.mem.Allocator,
    record_id: []const u8,
    field_path: []const u8,
    ordinal: i64,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(record_id.len > 0);
    std.debug.assert(field_path.len > 0);

    return std.fmt.allocPrint(arena, "{s}.{s}#{d}", .{ record_id, field_path, ordinal });
}

/// A value row with the record it belongs to, from a read of many records.
/// Many records' rows, read together: `rows[index]` belongs to `records[index]`, each
/// record's rows one after another, so a record's are one slice of `rows`.
pub const Many = struct {
    records: []const []const u8,
    rows: []const Row,
};

pub fn Store(comptime tables: tables_module.Tables) type {
    return struct {
        const table = tables.values;
        const search = tables.search;
        const field_scope = "type_id = ?1 AND (field = ?2 OR " ++
            "substr(field, 1, length(?2) + 1) IN (?2 || '.', ?2 || '@'))";

        /// `reader` is the caller's `*sdk.Ctx`, for the search text of a plugin's kind.
        pub fn write(
            known: []const kinds.Kind,
            reader: ?*anyopaque,
            connection: *db.Db,
            record_id: []const u8,
            slot: []const u8,
            type_id: []const u8,
            fields: []const Def,
            value: Value,
        ) Error!void {
            return write_sealed(
                known,
                reader,
                connection,
                record_id,
                slot,
                type_id,
                fields,
                value,
                null,
            );
        }

        /// `write`, each value of a type in a vault sealed as `sealing` says.
        pub fn write_sealed(
            known: []const kinds.Kind,
            reader: ?*anyopaque,
            connection: *db.Db,
            record_id: []const u8,
            slot: []const u8,
            type_id: []const u8,
            fields: []const Def,
            value: Value,
            sealing: ?*const Sealing,
        ) Error!void {
            std.debug.assert(record_id.len > 0);
            std.debug.assert(slot.len > 0 and slot.len <= slot_len_max);

            // Checked whole first: a document refused leaves what is stored as it was.
            _ = try document.count_rows(known, fields, value);

            try clear(connection, record_id, slot);

            var insert = try connection.prepare(
                "INSERT INTO " ++ table ++ " (record, slot, type_id, field, ordinal, kind, " ++
                    "value) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            );
            defer insert.finalize();

            var fts = try connection.prepare(
                "INSERT INTO " ++ search ++ " (text, record, slot, type_id, field) " ++
                    "VALUES (?1, ?2, ?3, ?4, ?5)",
            );
            defer fts.finalize();

            var writing: Writing = .{
                .insert = &insert,
                .fts = &fts,
                .record_id = record_id,
                .slot = slot,
                .type_id = type_id,
                .reader = reader,
                .sealing = sealing,
            };

            // Each row stored as the walk reaches it, while its path is there.
            _ = document.each_row(known, fields, value, .{
                .context = &writing,
                .row = Writing.row,
            }) catch |err| return writing.failed orelse err;

            if (writing.failed) |err| {
                return err;
            }
        }

        /// The rows of one document going into the tables, and the store's error that
        /// stopped them, if one did.
        const Writing = struct {
            insert: *db.Statement,
            fts: *db.Statement,
            record_id: []const u8,
            slot: []const u8,
            type_id: []const u8,
            reader: ?*anyopaque,
            sealing: ?*const Sealing = null,
            failed: ?Error = null,

            fn row(context: *anyopaque, flat: document.Flat) document.Error!void {
                const writing: *Writing = @ptrCast(@alignCast(context));

                std.debug.assert(writing.failed == null);

                writing.store(flat) catch |err| {
                    writing.failed = err;
                    return error.Invalid;
                };
            }

            /// A `.lookup` field's fingerprint, in its own row beside the sealed value.
            fn store_fingerprint(
                writing: *Writing,
                sealing: *const Sealing,
                row_flat: document.Flat,
            ) Error!void {
                std.debug.assert(row_flat.field.len > 0);

                const arena = sealing.arena;
                const text = switch (row_flat.value) {
                    .text => |text| text,
                    .integer => |number| try std.fmt.allocPrint(arena, "{d}", .{number}),
                    .real => |number| try std.fmt.allocPrint(arena, "{d}", .{number}),
                    // Spelled as its text before it reaches a row.
                    .value => unreachable,
                };
                const field_path = row_flat.field;
                const print = try sealed_value.fingerprint(arena, sealing.key, field_path, text);
                const insert = writing.insert;

                insert.reset();
                try insert.bind_text(1, writing.record_id);
                try insert.bind_text(2, writing.slot);
                try insert.bind_text(3, writing.type_id);
                try insert.bind_text(4, try sealed_value.lookup_field(arena, row_flat.field));
                try insert.bind_int(5, 0);
                try insert.bind_text(6, "text");
                try insert.bind_text(7, print);
                try insert.exec();
            }

            fn store(writing: *Writing, given: document.Flat) Error!void {
                std.debug.assert(given.field.len > 0);

                // A plugin kind's struct is kept as its JSON text, for this row only.
                var spelled: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
                defer spelled.deinit();

                var row_flat = given;

                if (given.value == .value) {
                    std.json.Stringify.value(given.value.value, .{}, &spelled.writer) catch {
                        return error.OutOfMemory;
                    };
                    row_flat.value = .{
                        .text = spelled.written(),
                    };
                }

                const insert = writing.insert;

                insert.reset();
                try insert.bind_text(1, writing.record_id);
                try insert.bind_text(2, writing.slot);
                try insert.bind_text(3, writing.type_id);
                try insert.bind_text(4, row_flat.field);
                try insert.bind_int(5, row_flat.ordinal);

                const sealed = if (writing.sealing) |sealing|
                    sealing.seals(row_flat.field, row_flat.column)
                else
                    false;

                // Sealed, any value is text kept as `long`: never in the lookup index, its
                // kind inside the seal.
                try insert.bind_text(6, if (sealed) "long" else @tagName(row_flat.column));

                if (sealed) {
                    const sealing = writing.sealing.?;
                    const at = try sealing_context(
                        sealing.arena,
                        writing.record_id,
                        row_flat.field,
                        row_flat.ordinal,
                    );
                    const plain: sealed_value.Value = switch (row_flat.value) {
                        .text => |text| .{
                            .text = text,
                        },
                        .integer => |number| .{
                            .integer = number,
                        },
                        .real => |number| .{
                            .real = number,
                        },
                        .value => unreachable,
                    };

                    const text = try sealed_value.seal(sealing.arena, sealing.key, at, plain);

                    try insert.bind_text(7, text);
                } else switch (row_flat.value) {
                    .text => |text| try insert.bind_text(7, text),
                    .integer => |number| try insert.bind_int(7, number),
                    .real => |number| try insert.bind_real(7, number),
                    .value => unreachable,
                }

                try insert.exec();

                if (sealed and writing.sealing.?.looks_up(row_flat.field)) {
                    try writing.store_fingerprint(writing.sealing.?, row_flat);
                }

                if (row_flat.searchable and !sealed) {
                    try writing.store_search(given, row_flat.value.text);
                }
            }

            /// The row's words in the search index: a plugin's kind is found by what its
            /// `.text` says, a struct by nothing else.
            fn store_search(writing: *Writing, given: document.Flat, kept: []const u8) Error!void {
                std.debug.assert(given.searchable);
                std.debug.assert(given.field.len > 0);

                const fts = writing.fts;
                const handed: Value = if (given.value == .value) given.value.value else .{
                    .string = kept,
                };
                const said = if (given.text != null and writing.reader != null)
                    given.text.?(writing.reader.?, given.kind, handed)
                else
                    null;
                const text = said orelse if (given.value == .value) return else kept;

                fts.reset();
                try fts.bind_text(1, text);
                try fts.bind_text(2, writing.record_id);
                try fts.bind_text(3, writing.slot);
                try fts.bind_text(4, writing.type_id);
                try fts.bind_text(5, given.field);
                try fts.exec();
            }
        };

        pub fn clear(connection: *db.Db, record_id: []const u8, slot: ?[]const u8) db.Error!void {
            std.debug.assert(record_id.len > 0);
            std.debug.assert(connection.transaction_depth <= 8);

            const statements = [_][:0]const u8{
                "DELETE FROM " ++ table ++ " WHERE record = ?1 AND (?2 IS NULL OR slot = ?2)",
                "DELETE FROM " ++ search ++ " WHERE record = ?1 AND (?2 IS NULL OR slot = ?2)",
            };

            inline for (statements) |sql| {
                var statement = try connection.prepare(sql);
                defer statement.finalize();

                try statement.bind_text(1, record_id);
                try statement.bind_optional_text(2, slot);
                try statement.exec();
            }
        }

        /// Make one slot the other: the target's rows go, the source's rows take its name.
        /// Nothing happens when the source slot is empty; answers whether it did.
        pub fn promote(
            connection: *db.Db,
            record_id: []const u8,
            from: []const u8,
            to: []const u8,
        ) db.Error!bool {
            std.debug.assert(record_id.len > 0);
            std.debug.assert(!std.mem.eql(u8, from, to));

            if (!try has_slot(connection, record_id, from)) {
                return false;
            }

            try clear(connection, record_id, to);

            const statements = [_][:0]const u8{
                "UPDATE " ++ table ++ " SET slot = ?3 WHERE record = ?1 AND slot = ?2",
                "UPDATE " ++ search ++ " SET slot = ?3 WHERE record = ?1 AND slot = ?2",
            };

            inline for (statements) |sql| {
                var statement = try connection.prepare(sql);
                defer statement.finalize();

                try statement.bind_text(1, record_id);
                try statement.bind_text(2, from);
                try statement.bind_text(3, to);
                try statement.exec();
            }

            return true;
        }

        /// Every slot a document has values in.
        pub fn slots_of(
            connection: *db.Db,
            arena: std.mem.Allocator,
            record_id: []const u8,
        ) db.Error![][]const u8 {
            std.debug.assert(record_id.len > 0);
            std.debug.assert(slot_len_max > 0);

            var select = try connection.prepare(
                "SELECT DISTINCT slot FROM " ++ table ++ " WHERE record = ?1 ORDER BY slot",
            );
            defer select.finalize();

            try select.bind_text(1, record_id);

            const Slot = struct {
                slot: []const u8,
            };
            var slots: std.ArrayList([]const u8) = .empty;

            while (try select.step()) {
                std.debug.assert(slots.items.len < 1000);

                const found = try select.read(Slot, arena);
                slots.append(arena, found.slot) catch return error.OutOfMemory;
            }

            return slots.items;
        }

        pub fn has_slot(connection: *db.Db, record_id: []const u8, slot: []const u8) db.Error!bool {
            std.debug.assert(record_id.len > 0);
            std.debug.assert(slot.len > 0);

            var select = try connection.prepare(
                "SELECT 1 FROM " ++ table ++ " WHERE record = ?1 AND slot = ?2 LIMIT 1",
            );
            defer select.finalize();

            try select.bind_text(1, record_id);
            try select.bind_text(2, slot);

            return try select.step();
        }

        pub fn read(
            connection: *db.Db,
            arena: std.mem.Allocator,
            record_id: []const u8,
            slot: []const u8,
        ) db.Error![]Row {
            std.debug.assert(record_id.len > 0);
            std.debug.assert(slot.len > 0);

            var select = try connection.prepare(
                "SELECT field, ordinal, value FROM " ++ table ++ " WHERE record = ?1 " ++
                    "AND slot = ?2 ORDER BY field, ordinal",
            );
            defer select.finalize();

            try select.bind_text(1, record_id);
            try select.bind_text(2, slot);

            const Cell = struct {
                field: []const u8,
                ordinal: i64,
                value: db.Any,
            };
            var rows: std.ArrayList(Row) = .empty;

            while (try select.step()) {
                std.debug.assert(rows.items.len < rows_max);

                const cell = try select.read(Cell, arena);
                const stored: Stored = switch (cell.value) {
                    .integer => |number| .{
                        .integer = number,
                    },
                    .real => |number| .{
                        .real = number,
                    },
                    .text => |text| .{
                        .text = text,
                    },
                    .blob, .null => unreachable,
                };

                rows.append(arena, .{
                    .field = cell.field,
                    .ordinal = cell.ordinal,
                    .value = stored,
                }) catch return error.OutOfMemory;
            }

            return rows.items;
        }

        /// The names, without any another one starts with: its rows are in
        /// that one's range already, and read once.
        fn covering(
            arena: std.mem.Allocator,
            names: []const []const u8,
        ) Error![]const []const u8 {
            std.debug.assert(names.len < 1 << 16);

            var kept: std.ArrayList([]const u8) = .empty;

            for (names, 0..) |name, index| {
                var covered = name.len == 0;

                for (names, 0..) |other, at| {
                    const shorter = other.len < name.len or (other.len == name.len and at < index);

                    if (shorter and std.mem.startsWith(u8, name, other)) {
                        covered = true;
                        break;
                    }
                }

                if (!covered) {
                    kept.append(arena, name) catch return error.OutOfMemory;
                }
            }

            return kept.items;
        }

        /// The rows of the fields `?3` names, each a range of the key: the
        /// field's own rows and its parts' (`name.part`, `name@combination`, `name~lookup`),
        /// sought record by record, never read past.
        const fields_from = "FROM carray(?1) r CROSS JOIN carray(?3) n CROSS JOIN " ++
            table ++ " v WHERE v.record = r.value AND v.slot = ?2 AND v.field >= n.value " ++
            "AND v.field < n.value || x'ff'";

        /// The rows of many records' copies in `slot`, one query for a page of them:
        /// grouped by record, each record's in `field, ordinal` order.
        /// With `fields`, only the rows of the fields it names (and of others whose names
        /// start with one of them): what a reader of those fields alone needs.
        pub fn read_many(
            connection: *db.Db,
            arena: std.mem.Allocator,
            record_ids: []const []const u8,
            slot: []const u8,
            fields: ?[]const []const u8,
        ) Error!Many {
            std.debug.assert(slot.len > 0);
            std.debug.assert(record_ids.len <= 1024);

            if (record_ids.len == 0) {
                return .{
                    .records = &.{},
                    .rows = &.{},
                };
            }

            const ids = record_ids;
            const names = if (fields) |wanted| try covering(arena, wanted) else null;
            var select = if (names == null) try connection.prepare(
                "SELECT record, field, ordinal, value FROM " ++ table ++ " WHERE record IN " ++
                    "(SELECT value FROM carray(?1)) AND slot = ?2 " ++
                    "ORDER BY record, field, ordinal",
            ) else try connection.prepare("SELECT v.record, v.field, v.ordinal, v.value " ++
                fields_from ++ " ORDER BY v.record, v.field, v.ordinal");
            defer select.finalize();

            try select.bind_texts(1, ids);
            try select.bind_text(2, slot);

            if (names) |kept| {
                try select.bind_texts(3, kept);
            }

            const Cell = struct {
                record: []const u8,
                field: []const u8,
                ordinal: i64,
                value: db.Any,
            };
            // Room for as many rows a record as most documents have, laid once: a list grown
            // in an arena keeps every outgrown copy, so it grows only past that.
            const room = record_ids.len * @as(usize, rows_expected);
            var records: std.ArrayList([]const u8) = try .initCapacity(arena, room);
            var rows: std.ArrayList(Row) = try .initCapacity(arena, room);

            while (try select.step()) {
                std.debug.assert(rows.items.len < rows_max * record_ids.len);

                const cell = try select.read(Cell, arena);
                const stored: Stored = switch (cell.value) {
                    .integer => |number| .{
                        .integer = number,
                    },
                    .real => |number| .{
                        .real = number,
                    },
                    .text => |text| .{
                        .text = text,
                    },
                    .blob, .null => unreachable,
                };

                records.append(arena, cell.record) catch return error.OutOfMemory;
                rows.append(arena, .{
                    .field = cell.field,
                    .ordinal = cell.ordinal,
                    .value = stored,
                }) catch return error.OutOfMemory;
            }

            return .{
                .records = records.items,
                .rows = rows.items,
            };
        }

        /// The records pointing at the target: through their live values, or (`editing`)
        /// their live or pending ones, what an editor sees.
        pub fn referrers(
            connection: *db.Db,
            arena: std.mem.Allocator,
            target_id: []const u8,
            slots: Slots,
        ) db.Error![]Referrer {
            std.debug.assert(target_id.len > 0);
            std.debug.assert(rows_max > 0);

            const select_live = "SELECT DISTINCT record, field FROM " ++ table ++
                " WHERE slot = 'live' AND kind = 'ref' AND value = ?1 ORDER BY record, field";
            const select_editing = "SELECT DISTINCT record, field FROM " ++ table ++
                " WHERE slot IN ('live', 'pending') AND kind = 'ref' AND value = ?1 " ++
                "ORDER BY record, field";
            var select = switch (slots) {
                .live => try connection.prepare(select_live),
                .editing => try connection.prepare(select_editing),
            };
            defer select.finalize();

            try select.bind_text(1, target_id);

            var found: std.ArrayList(Referrer) = .empty;

            while (try select.step()) {
                std.debug.assert(found.items.len < rows_max);
                const row = try select.read(Referrer, arena);
                found.append(arena, row) catch return error.OutOfMemory;
            }

            return found.items;
        }

        /// A page of `referrers` (live values only), after the pair `after` names, at most
        /// `limit`: what a list of them shows a page at a time.
        pub fn referrers_page(
            connection: *db.Db,
            arena: std.mem.Allocator,
            target_id: []const u8,
            after: Referrer,
            limit: u32,
        ) db.Error![]Referrer {
            std.debug.assert(target_id.len > 0);
            std.debug.assert(limit > 0 and limit <= 1000);

            var select = try connection.prepare("SELECT DISTINCT record, field FROM " ++ table ++
                " WHERE slot = 'live' AND kind = 'ref' AND value = ?1 AND " ++
                "(record, field) > (?2, ?3) ORDER BY record, field LIMIT ?4");
            defer select.finalize();

            try select.bind_text(1, target_id);
            try select.bind_text(2, after.record_id);
            try select.bind_text(3, after.field);
            try select.bind_int(4, limit);

            var found: std.ArrayList(Referrer) = .empty;

            while (try select.step()) {
                const row = try select.read(Referrer, arena);

                found.append(arena, row) catch return error.OutOfMemory;
            }

            std.debug.assert(found.items.len <= limit);

            return found.items;
        }

        /// Another document of a type (not `except`) holding a text value in a field, if any
        /// (unique lookups).
        pub fn find_by_text(
            connection: *db.Db,
            arena: std.mem.Allocator,
            type_id: []const u8,
            path: []const u8,
            text: []const u8,
            except: []const u8,
        ) db.Error!?[]const u8 {
            std.debug.assert(type_id.len > 0);
            std.debug.assert(path.len > 0);

            var select = try connection.prepare(
                "SELECT record FROM " ++ table ++ " WHERE type_id = ?1 AND field = ?2 " ++
                    "AND value = ?3 AND slot = 'live' AND kind <> 'long' AND record <> ?4 LIMIT 1",
            );
            defer select.finalize();

            try select.bind_text(1, type_id);
            try select.bind_text(2, path);
            try select.bind_text(3, text);
            try select.bind_text(4, except);

            if (!try select.step()) {
                return null;
            }

            const Found = struct {
                record: []const u8,
            };
            return (try select.read(Found, arena)).record;
        }

        /// Another document of a type (not `except`) holding a whole-number value in a field.
        pub fn find_by_integer(
            connection: *db.Db,
            arena: std.mem.Allocator,
            type_id: []const u8,
            path: []const u8,
            number: i64,
            except: []const u8,
        ) db.Error!?[]const u8 {
            std.debug.assert(type_id.len > 0);
            std.debug.assert(path.len > 0);

            var select = try connection.prepare(
                "SELECT record FROM " ++ table ++ " WHERE type_id = ?1 AND field = ?2 " ++
                    "AND value = ?3 AND slot = 'live' AND kind = 'int' AND record <> ?4 LIMIT 1",
            );
            defer select.finalize();

            try select.bind_text(1, type_id);
            try select.bind_text(2, path);
            try select.bind_int(3, number);
            try select.bind_text(4, except);

            if (!try select.step()) {
                return null;
            }

            const Found = struct {
                record: []const u8,
            };
            return (try select.read(Found, arena)).record;
        }

        /// One whole-number value of a document's slot (ordinal 0), or null when absent.
        pub fn read_integer(
            connection: *db.Db,
            arena: std.mem.Allocator,
            record_id: []const u8,
            slot: []const u8,
            path: []const u8,
        ) db.Error!?i64 {
            std.debug.assert(record_id.len > 0);
            std.debug.assert(path.len > 0);

            var select = try connection.prepare(
                "SELECT value FROM " ++ table ++ " WHERE record = ?1 AND slot = ?2 " ++
                    "AND field = ?3 AND ordinal = 0 AND kind = 'int'",
            );
            defer select.finalize();

            try select.bind_text(1, record_id);
            try select.bind_text(2, slot);
            try select.bind_text(3, path);

            if (!try select.step()) {
                return null;
            }

            const Found = struct {
                value: i64,
            };
            return (try select.read(Found, arena)).value;
        }

        /// The broken pointers, in the order of their target, holder and field: the next
        /// `limit` after `after`, for a reading that goes through them in pages. A pointer is
        /// broken when its target is in the trash or gone for good, or when a record of its
        /// holder's type may not reach its target's: `unshared` lists those pairs, as
        /// `"<holder type id> <target type id>"`. Holders in the trash and pointers at users
        /// are left out.
        pub fn suspect_links(
            connection: *db.Db,
            arena: std.mem.Allocator,
            after: LinkKey,
            unshared: []const []const u8,
            limit: u32,
        ) db.Error![]Link {
            std.debug.assert(limit > 0 and limit <= links_max);
            std.debug.assert(connection.transaction_depth <= 8);

            const documents = tables.documents;
            // A reference may point at a term (a media file's folder): one not trashed is
            // never suspect, a trashed one reads as trashed.
            const terms = tables_module.terms.documents;
            var select = try connection.prepare(
                "SELECT DISTINCT v.record, v.type_id, v.field, v.value, " ++
                    "coalesce(t.type_id, m.type_id, ''), coalesce(t.status, m.status, '') " ++
                    "FROM " ++ table ++ " v " ++
                    "JOIN " ++ documents ++ " h ON h.id = v.record " ++
                    "LEFT JOIN " ++ documents ++ " t ON t.id = v.value " ++
                    "LEFT JOIN " ++ terms ++ " m ON m.id = v.value " ++
                    "WHERE v.slot IN ('live', 'pending') AND v.kind = 'ref' " ++
                    "AND (m.id IS NULL OR m.status = 'trashed') " ++
                    "AND h.status <> 'trashed' AND v.value NOT IN (SELECT id FROM users) " ++
                    "AND (t.id IS NULL OR t.status = 'trashed' " ++
                    "OR v.type_id || ' ' || t.type_id IN carray(?5)) " ++
                    "AND (v.value, v.record, v.field) > (?1, ?2, ?3) " ++
                    "ORDER BY v.value, v.record, v.field LIMIT ?4",
            );
            defer select.finalize();

            try select.bind_text(1, after.target);
            try select.bind_text(2, after.holder);
            try select.bind_text(3, after.field);
            try select.bind_int(4, limit);
            try select.bind_texts(5, unshared);

            var found: std.ArrayList(Link) = .empty;

            while (try select.step()) {
                std.debug.assert(found.items.len < limit);

                const link = try select.read(Link, arena);

                found.append(arena, link) catch return error.OutOfMemory;
            }

            return found.items;
        }

        /// What Health counts: its cases (the broken pointers at one target, by the app of
        /// their holders when that decides it), those kept as they are and the rest; one
        /// statement. `unshared` as for `suspect_links`; `apps` each type in an app, as
        /// `"<type id> <app>"`. A kept case counts as kept while its reason and its number of
        /// holders are the ones it was kept with.
        pub fn health_counts(
            connection: *db.Db,
            arena: std.mem.Allocator,
            unshared: []const []const u8,
            apps: []const []const u8,
        ) db.Error!HealthCounts {
            std.debug.assert(connection.transaction_depth <= 8);
            std.debug.assert(apps.len <= unshared.len + apps.len);

            const documents = tables.documents;
            const terms = tables_module.terms.documents;
            var select = try connection.prepare(
                "WITH links AS (SELECT DISTINCT v.value AS target, v.record AS holder, " ++
                    "CASE WHEN t.id IS NULL AND m.id IS NULL THEN 'gone' " ++
                    "WHEN coalesce(t.status, m.status) = 'trashed' THEN 'deleted' " ++
                    "ELSE 'not_shared' END AS reason, " ++
                    "CASE WHEN t.status <> 'trashed' THEN coalesce((SELECT " ++
                    "substr(a.value, length(v.type_id) + 2) FROM carray(?2) a " ++
                    "WHERE substr(a.value, 1, length(v.type_id) + 1) = v.type_id || ' '), " ++
                    "'') ELSE '' END AS app " ++
                    "FROM " ++ table ++ " v " ++
                    "JOIN " ++ documents ++ " h ON h.id = v.record " ++
                    "LEFT JOIN " ++ documents ++ " t ON t.id = v.value " ++
                    "LEFT JOIN " ++ terms ++ " m ON m.id = v.value " ++
                    "WHERE v.slot IN ('live', 'pending') AND v.kind = 'ref' " ++
                    "AND (m.id IS NULL OR m.status = 'trashed') " ++
                    "AND h.status <> 'trashed' AND v.value NOT IN (SELECT id FROM users) " ++
                    "AND h.type_id IN (SELECT id FROM content_types) " ++
                    "AND (t.id IS NULL OR t.status = 'trashed' " ++
                    "OR v.type_id || ' ' || t.type_id IN carray(?1))) " ++
                    "SELECT count(*) FILTER (WHERE k.target IS NULL), count(k.target) " ++
                    "FROM (SELECT target, app, min(reason) AS reason, " ++
                    "count(DISTINCT holder) AS holders FROM links GROUP BY target, app) c " ++
                    "LEFT JOIN health_kept k ON k.target = c.target AND k.app = c.app " ++
                    "AND k.reason = c.reason AND k.holders = c.holders",
            );
            defer select.finalize();

            try select.bind_texts(1, unshared);
            try select.bind_texts(2, apps);

            const stepped = try select.step();

            std.debug.assert(stepped);

            const Counted = struct {
                open: i64,
                kept: i64,
            };
            const row = try select.read(Counted, arena);

            return .{
                .open = @intCast(row.open),
                .kept = @intCast(row.kept),
            };
        }

        /// One document's pointers at a target removed, in every slot: how many.
        pub fn delete_reference(
            connection: *db.Db,
            holder_id: []const u8,
            target_id: []const u8,
        ) db.Error!u32 {
            std.debug.assert(holder_id.len > 0);
            std.debug.assert(target_id.len > 0);

            var statement = try connection.prepare(
                "DELETE FROM " ++ table ++ " WHERE record = ?1 AND kind = 'ref' AND value = ?2",
            );
            defer statement.finalize();

            try statement.bind_text(1, holder_id);
            try statement.bind_text(2, target_id);
            try statement.exec();

            return connection.changes();
        }

        /// Every pointer at a document, in every slot of every document, removed: how many.
        pub fn delete_references(connection: *db.Db, target_id: []const u8) db.Error!u32 {
            std.debug.assert(target_id.len > 0);
            std.debug.assert(rows_max > 0);

            var statement = try connection.prepare(
                "DELETE FROM " ++ table ++ " WHERE kind = 'ref' AND value = ?1",
            );
            defer statement.finalize();

            try statement.bind_text(1, target_id);
            try statement.exec();

            return connection.changes();
        }

        /// One text value of a document's slot (ordinal 0), or null when absent.
        pub fn read_text(
            connection: *db.Db,
            arena: std.mem.Allocator,
            record_id: []const u8,
            slot: []const u8,
            path: []const u8,
        ) db.Error!?[]const u8 {
            std.debug.assert(record_id.len > 0);
            std.debug.assert(path.len > 0);

            var select = try connection.prepare(
                "SELECT value FROM " ++ table ++ " WHERE record = ?1 AND slot = ?2 " ++
                    "AND field = ?3 AND ordinal = 0 AND kind <> 'int' AND kind <> 'real'",
            );
            defer select.finalize();

            try select.bind_text(1, record_id);
            try select.bind_text(2, slot);
            try select.bind_text(3, path);

            if (!try select.step()) {
                return null;
            }

            const Found = struct {
                value: []const u8,
            };
            return (try select.read(Found, arena)).value;
        }

        pub fn delete_field(
            connection: *db.Db,
            type_id: []const u8,
            path: []const u8,
        ) db.Error!u32 {
            std.debug.assert(type_id.len > 0);
            std.debug.assert(path.len > 0);

            var removed: u32 = 0;
            const statements = [_][:0]const u8{
                "DELETE FROM " ++ table ++ " WHERE " ++ field_scope,
                "DELETE FROM " ++ search ++ " WHERE " ++ field_scope,
            };

            inline for (statements) |sql| {
                var statement = try connection.prepare(sql);
                defer statement.finalize();

                try statement.bind_text(1, type_id);
                try statement.bind_text(2, path);
                try statement.exec();
                removed += connection.changes();
            }

            return removed;
        }

        /// The values the field holds in a combination naming `dimension`
        /// (`path@language=pl`, and anything under one); `"*"` counts every combination.
        pub fn count_in_dimension(
            connection: *db.Db,
            type_id: []const u8,
            path: []const u8,
            dimension: []const u8,
        ) db.Error!u32 {
            std.debug.assert(type_id.len > 0);
            std.debug.assert(path.len > 0 and dimension.len > 0);

            var select = try connection.prepare(
                "SELECT count(*) FROM " ++ table ++ " WHERE type_id = ?1 AND " ++
                    "substr(field, 1, length(?2) + 1) = ?2 || '@' AND (?3 = '*' OR " ++
                    "instr(',' || substr(field, length(?2) + 2), ',' || ?3 || '=') > 0)",
            );
            defer select.finalize();

            try select.bind_text(1, type_id);
            try select.bind_text(2, path);
            try select.bind_text(3, dimension);

            std.debug.assert(try select.step());

            return @intCast(select.read_int());
        }

        pub fn count_field(connection: *db.Db, type_id: []const u8, path: []const u8) db.Error!u32 {
            std.debug.assert(type_id.len > 0);
            std.debug.assert(path.len > 0);

            var select = try connection.prepare(
                "SELECT count(*) FROM " ++ table ++ " WHERE " ++ field_scope,
            );
            defer select.finalize();

            try select.bind_text(1, type_id);
            try select.bind_text(2, path);

            std.debug.assert(try select.step());

            return @intCast(select.read_int());
        }
    };
}
