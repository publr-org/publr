//! The one query composed at runtime: which clauses a list has, and how many `?N` the
//! status filter takes, depend on the query. `build_list_sql` writes only literals and
//! placeholder numbers; every value still goes through `bind_query`.

const std = @import("std");
const db = @import("../../lib/db.zig");
const tables_module = @import("../tables.zig");
const list_filters = @import("list_filters.zig");
const access_store = @import("../access.zig");

pub const list_max: u32 = 200;
pub const statuses_filter_max: u32 = 64;
pub const type_ids_max: u32 = 256;
pub const Error = db.Error || error{ NotFound, Conflict };

/// What a write over many documents needs of each: in column order of `select_gathered`.
pub const Match = struct {
    /// Its place among the gathered.
    position: i64,
    id: []const u8,
    type_id: []const u8,
    status: []const u8,
    changed: bool,
    created_by: ?[]const u8,
    title: ?[]const u8,
};

pub const Record = @import("../../publr/model/document.zig").Record;

/// A list statement a reader going through many pages keeps (`list_kept`): prepared once
/// while the statement's text stays the same from page to page, finalized by `release` when
/// the reader is done, never left behind it.
pub const Kept = struct {
    /// Where the kept statement's text lives: memory that outlasts the pages.
    memory: std.mem.Allocator,
    sql: []const u8 = "",
    statement: ?db.Statement = null,

    pub fn release(kept: *Kept) void {
        std.debug.assert(kept.statement == null or kept.sql.len > 0);

        if (kept.statement) |*statement| {
            statement.finalize();
        }

        kept.statement = null;
        kept.sql = "";
    }

    /// The statement for `text`: the kept one, rewound, when its text is the same; else
    /// prepared and kept instead of the last.
    fn statement_for(kept: *Kept, connection: *db.Db, text: []const u8) Error!*db.Statement {
        std.debug.assert(text.len > 0);

        if (kept.statement != null and std.mem.eql(u8, kept.sql, text)) {
            kept.statement.?.reset();

            return &kept.statement.?;
        }

        kept.release();

        const sql = kept.memory.dupe(u8, text) catch return error.OutOfMemory;

        kept.statement = try connection.prepare_dynamic(sql);
        kept.sql = sql;

        return &kept.statement.?;
    }
};

/// Only the documents whose ids a JSON array lists.
const list_ids = " AND r.id IN (SELECT value FROM carray(?{d}))";

/// The copy a list reads of the record `r`: the live one, or its latest.
const live_slot = "'live'";
const pending_slot = "'pending'";
const latest_slot = "(CASE WHEN r.changed THEN 'pending' ELSE 'live' END)";

/// A condition on the copy a list reads, its `{s}` the slot. The latest copy depends on
/// the row (`r.changed`), and a subquery naming it would run again for every row (a
/// search over every record, each time); split by `r.changed`, each half runs once.
fn write_slotted(
    writer: *std.Io.Writer,
    query: Query,
    comptime clause: []const u8,
    args: anytype,
) error{OutOfMemory}!void {
    std.debug.assert(query.type_ids.len > 0);
    std.debug.assert(std.mem.startsWith(u8, clause, " AND "));

    if (!query.latest) {
        writer.print(clause, args ++ .{live_slot}) catch return error.OutOfMemory;
        return;
    }

    writer.writeAll(" AND (r.changed = 0") catch return error.OutOfMemory;
    writer.print(clause, args ++ .{live_slot}) catch return error.OutOfMemory;
    writer.writeAll(" OR r.changed = 1") catch return error.OutOfMemory;
    writer.print(clause, args ++ .{pending_slot}) catch return error.OutOfMemory;
    writer.writeAll(")") catch return error.OutOfMemory;
}

/// A fingerprint row a search compares: the row's field and the fingerprint of the words.
pub const SearchLookup = struct {
    field: []const u8,
    fingerprint: []const u8,
};

/// Lookup fields a search compares at most: a type has few.
pub const search_lookups_max: u32 = 8;

/// Which app's documents a list keeps: one app's, or the project's own (no app).
pub const App = union(enum) {
    none,
    name: []const u8,
};

pub const Order = @import("../../publr/model/document.zig").Order;

pub const Filter = list_filters.Filter;
pub const Operator = list_filters.Operator;
pub const filters_max = list_filters.filters_max;

/// An order by one of the record's own fields, by its indexed value; records without one
/// come last (`missing_first`: first), ties by id.
pub const Sort = struct {
    /// The field, for `column == .field`; empty for a record column.
    field: []const u8,
    /// A record's own column instead of a field: its id, or when made or last saved, in the
    /// order a query reads them (`records_by_id`, `records_by_created`, `records_by_updated`).
    column: Column = .field,
    descending: bool = false,
    missing_first: bool = false,
    /// Which records one statement reads: every one, sorted (`all`), or, on one type's live
    /// values, those holding a value in the values index's order (`valued`) or those without
    /// one by id (`missing`). Set by `list`, which reads the parts one after the other.
    part: Part = .all,

    pub const Part = enum { all, valued, missing };
    pub const Column = enum { field, id, created, updated };
};

/// Who created or last saved a document: this user, or (`exclude`) anyone but this user.
pub const Author = struct {
    id: []const u8,
    exclude: bool = false,
};

pub const Query = struct {
    /// The definitions the list spans, never empty: one for a type's own list, every type
    /// the caller may read for a list across the content.
    type_ids: []const []const u8,
    statuses: ?[]const []const u8 = null,
    /// Of these types only the documents in one of `live_statuses`: a caller reading
    /// drafts of some types the list spans and only live records of the rest.
    live_type_ids: []const []const u8 = &.{},
    live_statuses: []const []const u8 = &.{},
    /// Only these documents, by id.
    ids: ?[]const []const u8 = null,
    changed: ?bool = null,
    /// Only documents with a transition waiting (true), or without one (false).
    requested: ?bool = null,
    /// Only records with access rows of their own (true), or following their type (false).
    own_access: ?bool = null,
    search: ?[]const u8 = null,
    /// With `search`: records whose sealed field's fingerprint row (`<field>~lookup`) holds
    /// the fingerprint of the words searched also match (`.lookup`: an exact value found).
    search_lookups: []const SearchLookup = &.{},
    /// Conditions on the records' own fields, all of them kept.
    filters: []const Filter = &.{},
    created_by: ?Author = null,
    updated_by: ?Author = null,
    /// Bounds on the timestamps, milliseconds: `after` inclusive, `before` exclusive.
    created_after_ms: ?i64 = null,
    created_before_ms: ?i64 = null,
    updated_after_ms: ?i64 = null,
    updated_before_ms: ?i64 = null,
    app: ?App = null,
    /// Match, name and order by each record's latest copy (its pending changes when it has
    /// some, else its live document) instead of the live one: what the admin and the API
    /// read. A page drawn for a visitor reads live copies only.
    latest: bool = false,
    order: Order = .updated_desc,
    /// Read without a staff grant: only records access opens to the reader, whose who keys
    /// (`model/access.zig`) this lists, by rows whose status is in `access_live`.
    reader_keys: ?[]const []const u8 = null,
    access_live: []const []const u8 = &.{"active"},
    /// What plugins' rules opened to the reader, `rule:<name> <record id>` each.
    access_opened: []const []const u8 = &.{},
    /// Ordered by a field instead of `order`.
    sort: ?Sort = null,
    /// Records after this id, in id order, instead of `order` and `offset`: a reader going
    /// through every record a page at a time, each page picked up where the last ended.
    after_id: ?[]const u8 = null,
    /// Each record's title and slug read with it: a reader that never shows them (a query,
    /// a field's children) leaves them out, and with them two joins a record.
    /// Only for a list in a record column's order (`order`, not a title or a field).
    named: bool = true,
    limit: u32 = 50,
    offset: u32 = 0,
};

/// One bound on a timestamp column, in the order they are written and bound.
const Bound = struct {
    column: []const u8,
    operator: []const u8,
    value: ?i64,
};

fn bounds_of(query: Query) [4]Bound {
    std.debug.assert(query.type_ids.len > 0);
    std.debug.assert(query.limit <= list_max);

    return .{
        .{
            .column = "created_at",
            .operator = ">=",
            .value = query.created_after_ms,
        },
        .{
            .column = "created_at",
            .operator = "<",
            .value = query.created_before_ms,
        },
        .{
            .column = "updated_at",
            .operator = ">=",
            .value = query.updated_after_ms,
        },
        .{
            .column = "updated_at",
            .operator = "<",
            .value = query.updated_before_ms,
        },
    };
}

pub fn List(comptime tables: tables_module.Tables) type {
    return struct {
        const table = tables.documents;
        const values = tables.values;

        /// The columns of a Record, in order, from the documents table `r` joined with
        /// its definition `t` and its live title `title` and slug `slug` values.
        const record_columns = "r.id, r.type_id, t.handle, r.status, r.changed, r.version, " ++
            "title.value, slug.value, r.created_by, r.updated_by, r.created_at, r.updated_at, " ++
            "r.app, r.requested, r.requested_by, r.held_back, r.pending_held_back";
        /// The same columns without the title and slug: null each.
        const bare_columns = "r.id, r.type_id, t.handle, r.status, r.changed, r.version, " ++
            "NULL, NULL, r.created_by, r.updated_by, r.created_at, r.updated_at, " ++
            "r.app, r.requested, r.requested_by, r.held_back, r.pending_held_back";
        /// The type's title and slug fields, as each joined row would look them up in its
        /// definition: `title_of` and `slug_of` name the type `t` by its id.
        const title_of = "json_extract(t.definition, '$.title_field')";
        const slug_of = "(SELECT f.value ->> 'name' " ++
            "FROM field_groups g, json_each(g.definition, '$.fields') f " ++
            "WHERE g.scope = '" ++ tables.definitions ++ "' AND g.owner = t.id " ++
            "AND f.value ->> 'kind' = 'slug' LIMIT 1)";

        /// The definition `t`, the title `title` and the slug `slug` of the copy `slot`,
        /// their field names found by `title_field` and `slug_field`.
        fn joins(
            comptime slot: []const u8,
            comptime title_field: []const u8,
            comptime slug_field: []const u8,
        ) []const u8 {
            comptime std.debug.assert(slot.len > 0);

            return "JOIN " ++ tables.definitions ++ " t ON t.id = r.type_id " ++
                "LEFT JOIN " ++ values ++ " title ON title.record = r.id AND title.slot = " ++
                slot ++ " AND title.ordinal = 0 AND title.field = " ++ title_field ++ " " ++
                "LEFT JOIN " ++ values ++ " slug ON slug.record = r.id AND slug.slot = " ++
                slot ++ " AND slug.ordinal = 0 AND slug.field = " ++ slug_field;
        }
        const record_joins = joins(live_slot, title_of, slug_of);
        /// A list's joins: each type's title and slug fields read from its definition once a
        /// statement (`named`), not again for every row joined.
        const named_joins = " JOIN named n ON n.id = r.type_id " ++
            joins(live_slot, "n.title_field", "n.slug_field");
        const named_latest_joins = " JOIN named n ON n.id = r.type_id " ++
            joins(latest_slot, "n.title_field", "n.slug_field");
        pub const select_record = "SELECT " ++ record_columns ++ " FROM " ++ table ++ " r " ++
            record_joins;
        const select_named = "SELECT " ++ record_columns ++ " FROM " ++ table ++ " r" ++
            named_joins;
        const select_named_latest = "SELECT " ++ record_columns ++ " FROM " ++ table ++ " r" ++
            named_latest_joins;
        /// The same, each record reached from its value `o` in the field a list is ordered by:
        /// the values index named and `CROSS JOIN` keeping it outermost, so the page is the
        /// first rows read whatever the planner would guess.
        const select_values = "SELECT " ++ record_columns ++ " FROM " ++ values ++
            " o INDEXED BY record_values_lookup CROSS JOIN " ++ table ++
            " r ON r.id = o.record" ++ named_joins;
        const select_values_latest = "SELECT " ++ record_columns ++ " FROM " ++ values ++
            " o INDEXED BY record_values_lookup CROSS JOIN " ++ table ++
            " r ON r.id = o.record" ++ named_latest_joins;

        /// A list in a record column's order: its records walked in `index`, outermost, the
        /// type's field names and each record's title and slug joined after.
        fn select_in_order(comptime index: []const u8, comptime latest: bool) []const u8 {
            comptime std.debug.assert(index.len > 0);

            const slot = if (latest) latest_slot else live_slot;

            return "SELECT " ++ record_columns ++ " FROM " ++ table ++ " r INDEXED BY " ++ index ++
                " CROSS JOIN named n ON n.id = r.type_id " ++
                joins(slot, "n.title_field", "n.slug_field");
        }

        /// The joins bring one row per document, so a list ordered by a row column picks
        /// its page from the table alone and joins the page; a list ordered by title needs
        /// the join first.
        const list_by_record = "SELECT " ++ record_columns ++ " FROM (SELECT * FROM " ++
            table ++ " r WHERE ";
        const list_bare = "SELECT " ++ bare_columns ++ " FROM (SELECT * FROM " ++ table ++
            " r WHERE ";
        const bare_joins = " JOIN " ++ tables.definitions ++ " t ON t.id = r.type_id";
        const list_by_title = select_named ++ " WHERE ";
        const list_latest_by_title = select_named_latest ++ " WHERE ";
        const list_search = " AND r.id IN (SELECT record FROM " ++ tables.search ++
            " WHERE " ++ tables.search ++ " MATCH ?{d} AND slot = {s})";
        const FieldFilters = list_filters.Writer(table, values, tables.assignments);

        /// The search, or a lookup field's fingerprint matching, in the slot each record
        /// is read in: `search` at `at`, then each lookup's field and fingerprint.
        fn write_search_or_lookups(
            writer: *std.Io.Writer,
            query: Query,
            at: u32,
        ) error{OutOfMemory}!void {
            std.debug.assert(query.search_lookups.len <= search_lookups_max);
            std.debug.assert(query.search != null);

            if (!query.latest) {
                writer.writeAll(" AND ") catch return error.OutOfMemory;
                try write_matches(writer, query, at, live_slot);

                return;
            }

            writer.writeAll(" AND ((r.changed = 0 AND ") catch return error.OutOfMemory;
            try write_matches(writer, query, at, live_slot);
            writer.writeAll(") OR (r.changed = 1 AND ") catch return error.OutOfMemory;
            try write_matches(writer, query, at, pending_slot);
            writer.writeAll("))") catch return error.OutOfMemory;
        }

        fn write_matches(
            writer: *std.Io.Writer,
            query: Query,
            at: u32,
            comptime slot: []const u8,
        ) error{OutOfMemory}!void {
            std.debug.assert(at > 0);

            writer.print("(r.id IN (SELECT record FROM " ++ tables.search ++ " WHERE " ++
                tables.search ++ " MATCH ?{d} AND slot = " ++ slot ++ ")", .{at}) catch
                return error.OutOfMemory;

            for (0..query.search_lookups.len) |index| {
                const field_at = at + 1 + 2 * @as(u32, @intCast(index));

                writer.print(" OR r.id IN (SELECT record FROM " ++ values ++ " WHERE " ++
                    "field = ?{d} AND value = ?{d} AND slot = " ++ slot ++ ")", .{
                    field_at,
                    field_at + 1,
                }) catch return error.OutOfMemory;
            }

            writer.writeAll(")") catch return error.OutOfMemory;
        }

        pub fn list(connection: *db.Db, arena: std.mem.Allocator, query: Query) Error![]Record {
            std.debug.assert(query.type_ids.len > 0 and query.type_ids.len <= type_ids_max);
            std.debug.assert(query.limit <= list_max);

            if (try walks_index(connection, query)) {
                return list_walked(connection, arena, query);
            }

            const text = try build_list_sql(arena, query);
            var select = try connection.prepare_dynamic(text);
            defer select.finalize();

            return rows_of(&select, arena, query);
        }

        /// Whether a list ordered by a field reads its page from the values index in order
        /// (`list_walked`), never sorting every record: one record type, read live, or read
        /// latest while none of its records has pending changes (each record's latest copy
        /// is then its live one).
        fn walks_index(connection: *db.Db, query: Query) Error!bool {
            std.debug.assert(query.type_ids.len > 0);

            const sort = query.sort orelse return false;
            const record_values = comptime std.mem.eql(u8, values, "record_values");

            if (!record_values or query.type_ids.len != 1 or query.after_id != null) {
                return false;
            }

            std.debug.assert(sort.part == .all);
            std.debug.assert(sort.field.len > 0 or sort.column != .field);

            // A record's own column is the same in every copy.
            if (!query.latest or sort.column != .field) {
                return true;
            }

            var changed = try connection.prepare("SELECT 1 FROM " ++ table ++
                " WHERE type_id = ?1 AND changed = 1 LIMIT 1");
            defer changed.finalize();

            try changed.bind_text(1, query.type_ids[0]);

            return !try changed.step();
        }

        /// A page of a list ordered by a field, read in two parts, each from its own
        /// statement: the records holding a value, walked in the values index's order, and
        /// those without one, by id; `missing_first` puts the second before the first. Each
        /// reads only up to the page's end, however many records the type has; a part is
        /// counted only when the page starts past its end.
        fn list_walked(connection: *db.Db, arena: std.mem.Allocator, query: Query) Error![]Record {
            std.debug.assert(query.sort != null and query.type_ids.len == 1);
            std.debug.assert(query.limit <= list_max);

            const sort = query.sort.?;
            // A record column is never missing; nor is a field every record holds.
            const whole = sort.column != .field or try none_missing(connection, query);
            const parts: []const Sort.Part = if (whole)
                &.{.valued}
            else if (sort.missing_first)
                &.{ .missing, .valued }
            else
                &.{ .valued, .missing };
            var records: std.ArrayList(Record) = .empty;
            var offset = query.offset;

            for (parts, 0..) |part, index| {
                const wanted = query.limit - @as(u32, @intCast(records.items.len));

                if (wanted == 0) {
                    break;
                }

                var asked = query;

                asked.sort.?.part = part;
                asked.offset = offset;
                asked.limit = wanted;

                const text = try build_list_sql(arena, asked);
                var select = try connection.prepare_dynamic(text);
                defer select.finalize();

                const rows = try rows_of(&select, arena, asked);

                records.appendSlice(arena, rows) catch return error.OutOfMemory;

                if (rows.len == wanted or index + 1 == parts.len) {
                    break;
                }

                // The page goes on into the next part: from its start when this part gave
                // rows, else past as many of its records as this part holds.
                const passed = if (rows.len > 0)
                    offset
                else
                    try count_part(connection, arena, asked);

                offset -|= passed;
            }

            return records.items;
        }

        /// Whether every record of the list's type holds the field it is ordered by, from
        /// the kept counts (`record_counts`): its records and its live values, as many.
        fn none_missing(connection: *db.Db, query: Query) Error!bool {
            std.debug.assert(query.type_ids.len == 1);

            var counted = try connection.prepare("SELECT " ++
                "COALESCE((SELECT n FROM record_counts WHERE type_id = ?1 AND field = ''), 0) " ++
                "= COALESCE((SELECT n FROM record_counts WHERE type_id = ?1 AND field = ?2), 0)");
            defer counted.finalize();

            try counted.bind_text(1, query.type_ids[0]);
            try counted.bind_text(2, query.sort.?.field);

            if (!try counted.step()) {
                return false;
            }

            const same = try counted.read(struct {
                same: i64,
            }, std.heap.page_allocator);

            return same.same != 0;
        }

        /// How many records one part of a walked list (`list_walked`) holds.
        fn count_part(connection: *db.Db, arena: std.mem.Allocator, query: Query) Error!u32 {
            std.debug.assert(query.sort != null and query.sort.?.part != .all);

            var counting = query;

            counting.limit = 0;

            const text = try build_list_sql(arena, counting);
            var sql: std.Io.Writer.Allocating = .init(arena);

            sql.writer.print("SELECT COUNT(*) AS count FROM ({s})", .{text}) catch {
                return error.OutOfMemory;
            };

            var select = try connection.prepare_dynamic(sql.written());
            defer select.finalize();

            _ = try rows_bound(&select, counting);

            if (!try select.step()) {
                return 0;
            }

            const counted = try select.read(struct {
                count: i64,
            }, arena);

            return @intCast(@max(0, counted.count));
        }

        /// `list` with the statement `kept` for the reader's next page, rewound after.
        pub fn list_kept(
            connection: *db.Db,
            arena: std.mem.Allocator,
            query: Query,
            kept: *Kept,
        ) Error![]Record {
            std.debug.assert(query.type_ids.len > 0 and query.type_ids.len <= type_ids_max);
            std.debug.assert(query.limit <= list_max);

            const select = try kept.statement_for(connection, try build_list_sql(arena, query));
            // Rewound once read: a statement left part-way holds the database open.
            defer select.reset();

            return rows_of(select, arena, query);
        }

        /// The rows of the list statement `select` (`build_list_sql`), bound and read.
        fn rows_of(select: *db.Statement, arena: std.mem.Allocator, query: Query) Error![]Record {
            std.debug.assert(query.limit <= list_max);
            std.debug.assert(query.type_ids.len > 0);

            _ = try rows_bound(select, query);

            var records: std.ArrayList(Record) = .empty;

            while (try select.step()) {
                std.debug.assert(records.items.len < list_max);
                const row = try select.read(Record, arena);
                records.append(arena, row) catch return error.OutOfMemory;
            }

            return records.items;
        }

        /// The list statement's values bound (`bind_query`), and the field it is ordered by.
        fn rows_bound(select: *db.Statement, query: Query) Error!u31 {
            std.debug.assert(query.type_ids.len > 0);

            const next = try bind_query(select, query);

            if (query.sort != null and query.after_id == null and query.sort.?.column == .field) {
                try select.bind_text(next, query.sort.?.field);

                return next + 1;
            }

            return next;
        }

        /// Every document the conditions keep, gathered into a temporary table of this
        /// connection, in id order: a write over every one of them reads them a part at a
        /// time (`gathered`) without asking the conditions again. Answers how many.
        pub fn gather(connection: *db.Db, arena: std.mem.Allocator, query: Query) Error!u32 {
            std.debug.assert(query.type_ids.len > 0 and query.type_ids.len <= type_ids_max);
            std.debug.assert(connection.transaction_depth >= 1);

            try connection.exec("CREATE TEMP TABLE IF NOT EXISTS " ++ gathered_table ++
                " (id TEXT NOT NULL)");
            try connection.exec("DELETE FROM temp." ++ gathered_table);

            var sql: std.Io.Writer.Allocating = .init(arena);
            const head = "INSERT INTO temp." ++ gathered_table ++ " (id) SELECT r.id FROM " ++
                table ++ " r WHERE ";

            sql.writer.writeAll(head) catch return error.OutOfMemory;
            _ = try write_conditions(&sql.writer, query);
            sql.writer.writeAll(" ORDER BY r.id") catch return error.OutOfMemory;

            var insert = try connection.prepare_dynamic(sql.written());
            defer insert.finalize();

            _ = try bind_query(&insert, query);
            try insert.exec();

            return @intCast(connection.changes());
        }

        /// The gathered documents after `position`, up to `limit`, as they are now.
        pub fn gathered(
            connection: *db.Db,
            arena: std.mem.Allocator,
            position: i64,
            limit: u32,
        ) Error![]Match {
            std.debug.assert(position >= 0);
            std.debug.assert(limit > 0 and limit <= list_max);

            var select = try connection.prepare(select_gathered);
            defer select.finalize();

            try select.bind_int(1, position);
            try select.bind_int(2, limit);

            var rows: std.ArrayList(Match) = .empty;

            while (try select.step()) {
                std.debug.assert(rows.items.len < limit);
                rows.append(arena, try select.read(Match, arena)) catch return error.OutOfMemory;
            }

            return rows.items;
        }

        /// The gathered documents forgotten.
        pub fn release(connection: *db.Db) Error!void {
            std.debug.assert(connection.transaction_depth <= 8);
            std.debug.assert(gathered_table.len > 0);

            try connection.exec("DROP TABLE IF EXISTS temp." ++ gathered_table);
        }

        const gathered_table = "gathered_" ++ table;
        const select_gathered = "SELECT g.rowid, r.id, r.type_id, r.status, r.changed, " ++
            "r.created_by, title.value FROM temp." ++ gathered_table ++ " g JOIN " ++ table ++
            " r ON r.id = g.id JOIN " ++ tables.definitions ++ " t ON t.id = r.type_id " ++
            "LEFT JOIN " ++ values ++ " title ON title.record = r.id " ++
            "AND title.slot = 'live' AND title.ordinal = 0 " ++
            "AND title.field = json_extract(t.definition, '$.title_field') " ++
            "WHERE g.rowid > ?1 ORDER BY g.rowid LIMIT ?2";

        /// How many documents the query's conditions keep, its limit and offset aside.
        pub fn count(connection: *db.Db, arena: std.mem.Allocator, query: Query) Error!u32 {
            std.debug.assert(query.type_ids.len > 0 and query.type_ids.len <= type_ids_max);
            std.debug.assert(query.limit <= list_max);

            var sql: std.Io.Writer.Allocating = .init(arena);
            const head = "SELECT COUNT(*) AS count FROM " ++ table ++ " r WHERE ";

            sql.writer.writeAll(head) catch return error.OutOfMemory;
            _ = try write_conditions(&sql.writer, query);

            var select = try connection.prepare_dynamic(sql.written());
            defer select.finalize();

            _ = try bind_query(&select, query);

            if (!try select.step()) {
                return 0;
            }

            const counted = try select.read(struct {
                count: i64,
            }, arena);

            return @intCast(@max(0, counted.count));
        }

        /// The statement's first words: each listed type's title and slug fields, `named`,
        /// read from its definition once. Its ids are the first placeholders, as the
        /// conditions bind them.
        fn write_named(writer: *std.Io.Writer, query: Query) Error!void {
            std.debug.assert(query.type_ids.len > 0);
            std.debug.assert(query.type_ids.len <= type_ids_max);

            var bind_index: u32 = 1;

            writer.writeAll("WITH named(id, title_field, slug_field) AS MATERIALIZED " ++
                "(SELECT t.id, " ++ title_of ++ ", " ++ slug_of ++ " FROM " ++
                tables.definitions ++ " t WHERE t.id IN (") catch return error.OutOfMemory;
            try write_placeholders(writer, @intCast(query.type_ids.len), &bind_index);
            writer.writeAll(")) ") catch return error.OutOfMemory;
        }

        fn build_list_sql(arena: std.mem.Allocator, query: Query) Error![]const u8 {
            std.debug.assert(query.type_ids.len > 0);
            std.debug.assert(query.limit <= list_max);

            var sql: std.Io.Writer.Allocating = .init(arena);
            const writer = &sql.writer;
            const limit = @min(query.limit, list_max);

            // Read after an id, the list goes in id order whatever it was asked to be in.
            const by_id = query.after_id != null;
            const by_title = query.order == .title_asc or query.order == .title_desc;
            const bare = !query.named;

            std.debug.assert(!bare or by_id or (query.sort == null and !by_title));

            if (!bare) {
                try write_named(writer, query);
            }

            if (query.sort != null and !by_id) {
                try write_by_field(arena, writer, query, query.sort.?);
            } else if (by_title and !by_id) {
                const head = if (query.latest) list_latest_by_title else list_by_title;
                const direction = if (query.order == .title_desc) " DESC" else "";

                writer.writeAll(head) catch return error.OutOfMemory;
                _ = try write_conditions(writer, query);
                writer.print(" ORDER BY title.value{s}, r.id LIMIT {d} OFFSET {d}", .{
                    direction,
                    limit,
                    query.offset,
                }) catch return error.OutOfMemory;
            } else {
                const order: []const u8 = if (by_id) " ORDER BY r.id" else switch (query.order) {
                    .updated_desc => " ORDER BY r.updated_at DESC, r.id",
                    .updated_asc => " ORDER BY r.updated_at, r.id",
                    .created_desc => " ORDER BY r.created_at DESC, r.id",
                    .created_asc => " ORDER BY r.created_at, r.id",
                    .status_asc => " ORDER BY r.status, r.id",
                    .status_desc => " ORDER BY r.status DESC, r.id",
                    .title_asc, .title_desc => unreachable,
                };

                writer.writeAll(if (bare) list_bare else list_by_record) catch {
                    return error.OutOfMemory;
                };
                _ = try write_conditions(writer, query);
                writer.print("{s} LIMIT {d} OFFSET {d}) r {s}{s}", .{
                    order,
                    limit,
                    query.offset,
                    if (bare) bare_joins else if (query.latest) named_latest_joins else named_joins,
                    order,
                }) catch return error.OutOfMemory;
            }

            return sql.toOwnedSlice() catch return error.OutOfMemory;
        }

        /// Ordered by a field's value, joined as `o` after the conditions' placeholders.
        fn write_by_field(
            arena: std.mem.Allocator,
            writer: *std.Io.Writer,
            query: Query,
            sort: Sort,
        ) Error!void {
            std.debug.assert(sort.field.len > 0 or sort.column != .field);
            std.debug.assert(query.limit <= list_max);

            var conditions: std.Io.Writer.Allocating = .init(arena);
            const field = try write_conditions(&conditions.writer, query);
            const head = if (query.latest) select_named_latest else select_named;
            const slot = if (query.latest) latest_slot else live_slot;
            const direction = if (sort.descending) " DESC" else "";
            const missing = if (sort.missing_first) " DESC" else "";
            // A count of a part (`count_part`) reads it whole.
            var window_buffer: [64]u8 = undefined;
            const counted = sort.part != .all and query.limit == 0;
            const window = if (counted) "" else std.fmt.bufPrint(
                &window_buffer,
                " LIMIT {d} OFFSET {d}",
                .{ @min(query.limit, list_max), query.offset },
            ) catch unreachable;

            if (sort.column != .field) {
                const keys: []const u8 = switch (sort.column) {
                    .field => unreachable,
                    .id => "r.id",
                    .created => if (sort.descending)
                        "r.created_at / 1000 DESC, r.created_at % 1000 = 0 DESC, " ++
                            "r.created_at % 1000 DESC"
                    else
                        "r.created_at / 1000, r.created_at % 1000 = 0, r.created_at % 1000",
                    .updated => if (sort.descending)
                        "r.updated_at / 1000 DESC, r.updated_at % 1000 = 0 DESC, " ++
                            "r.updated_at % 1000 DESC"
                    else
                        "r.updated_at / 1000, r.updated_at % 1000 = 0, r.updated_at % 1000",
                };
                const by_id_descending = sort.column == .id and sort.descending;
                const from = switch (sort.column) {
                    .field => unreachable,
                    .id => if (query.latest)
                        comptime select_in_order("records_by_id", true)
                    else
                        comptime select_in_order("records_by_id", false),
                    .created => if (query.latest)
                        comptime select_in_order("records_by_created", true)
                    else
                        comptime select_in_order("records_by_created", false),
                    .updated => if (query.latest)
                        comptime select_in_order("records_by_updated", true)
                    else
                        comptime select_in_order("records_by_updated", false),
                };

                writer.print("{s} WHERE {s} ORDER BY {s}{s}{s}", .{
                    from,
                    conditions.written(),
                    keys,
                    if (by_id_descending) " DESC" else if (sort.column == .id) "" else ", r.id",
                    window,
                }) catch return error.OutOfMemory;

                return;
            }

            switch (sort.part) {
                .all => writer.print("{s} LEFT JOIN {s} o ON o.record = r.id AND o.ordinal = 0 " ++
                    "AND o.field = ?{d} AND o.slot = {s} WHERE {s} ORDER BY o.value IS NULL{s}, " ++
                    "o.value{s}, r.id{s}", .{
                    head,
                    values,
                    field,
                    slot,
                    conditions.written(),
                    missing,
                    direction,
                    window,
                }) catch return error.OutOfMemory,
                // From the values index (`record_values_lookup`: type, field, value, record,
                // live values but long text), in its order: the page's rows are the first
                // ones read. `CROSS JOIN` keeps the values the outer loop.
                .valued => writer.print("{s} WHERE o.type_id = ?1 AND o.field = ?{d} " ++
                    "AND o.slot = 'live' AND o.kind <> 'long' AND o.ordinal = 0 AND {s} " ++
                    "ORDER BY o.value{s}, o.record{s}", .{
                    if (query.latest) select_values_latest else select_values,
                    field,
                    conditions.written(),
                    direction,
                    window,
                }) catch return error.OutOfMemory,
                .missing => writer.print("{s} WHERE {s} AND NOT EXISTS (SELECT 1 FROM {s} o " ++
                    "WHERE o.record = r.id AND o.slot = 'live' AND o.field = ?{d} " ++
                    "AND o.ordinal = 0) ORDER BY r.id{s}", .{
                    head,
                    conditions.written(),
                    values,
                    field,
                    window,
                }) catch return error.OutOfMemory,
            }
        }

        /// One field's filter on the copy the list reads.
        fn write_filter(
            writer: *std.Io.Writer,
            query: Query,
            filter: Filter,
            bind_index: u32,
        ) Error!void {
            std.debug.assert(bind_index > 1);
            std.debug.assert(list_filters.valid(filter));

            const one_type = query.type_ids.len == 1;

            if (!query.latest) {
                return FieldFilters.write(writer, filter, live_slot, one_type, bind_index);
            }

            writer.writeAll(" AND (r.changed = 0") catch return error.OutOfMemory;
            try FieldFilters.write(writer, filter, live_slot, one_type, bind_index);
            writer.writeAll(" OR r.changed = 1") catch return error.OutOfMemory;
            try FieldFilters.write(writer, filter, pending_slot, one_type, bind_index);
            writer.writeAll(")") catch return error.OutOfMemory;
        }

        /// Every condition on `r`, with placeholders numbered as `bind_query` binds them;
        /// answers the next placeholder's number.
        fn write_conditions(writer: *std.Io.Writer, query: Query) Error!u32 {
            std.debug.assert(query.type_ids.len > 0);
            std.debug.assert(query.type_ids.len <= type_ids_max);

            var bind_index: u32 = 1;
            // `+`: one type's records holding a value start from the values index (`looked_up`).
            const head = if (looked_up(query)) "+r.type_id IN (" else "r.type_id IN (";

            writer.writeAll(head) catch return error.OutOfMemory;
            try write_placeholders(writer, @intCast(query.type_ids.len), &bind_index);
            writer.writeAll(")") catch return error.OutOfMemory;

            if (query.statuses) |statuses| {
                std.debug.assert(statuses.len <= statuses_filter_max);
                writer.writeAll(" AND r.status IN (") catch return error.OutOfMemory;
                try write_placeholders(writer, @intCast(statuses.len), &bind_index);
                writer.writeAll(")") catch return error.OutOfMemory;
            }

            try write_live_types(writer, query, &bind_index);

            if (query.ids != null) {
                writer.print(list_ids, .{bind_index}) catch return error.OutOfMemory;
                bind_index += 1;
            }

            if (query.changed) |changed| {
                const clause: []const u8 = if (changed)
                    " AND r.changed = 1"
                else
                    " AND r.changed = 0";
                writer.writeAll(clause) catch return error.OutOfMemory;
            }

            if (query.requested) |requested| {
                const clause: []const u8 = if (requested)
                    " AND r.requested <> ''"
                else
                    " AND r.requested = ''";
                writer.writeAll(clause) catch return error.OutOfMemory;
            }

            std.debug.assert(query.filters.len <= filters_max);

            for (query.filters) |filter| {
                try write_filter(writer, query, filter, bind_index);
                bind_index += list_filters.binds_of(filter);
            }

            if (query.search != null and query.search_lookups.len > 0) {
                try write_search_or_lookups(writer, query, bind_index);
                bind_index += 1 + 2 * @as(u32, @intCast(query.search_lookups.len));
            } else if (query.search != null) {
                try write_slotted(writer, query, list_search, .{bind_index});
                bind_index += 1;
            }

            try write_author(writer, "created_by", query.created_by, &bind_index);
            try write_author(writer, "updated_by", query.updated_by, &bind_index);

            for (bounds_of(query)) |bound| {
                if (bound.value != null) {
                    const args = .{ bound.column, bound.operator, bind_index };
                    writer.print(" AND r.{s} {s} ?{d}", args) catch return error.OutOfMemory;
                    bind_index += 1;
                }
            }

            if (query.app) |app| {
                try write_app(writer, app, bind_index);

                if (app == .name) {
                    bind_index += 1;
                }
            }

            try write_access(writer, query, &bind_index);
            try write_after(writer, query, &bind_index);

            return bind_index;
        }
    };
}

/// Whether a filter finds its records through the values index: one type's records holding
/// a value, or one of a few, in a field. Never when the list walks a record column's own
/// index (`select_in_order`).
fn looked_up(query: Query) bool {
    std.debug.assert(query.filters.len <= filters_max);

    const walks_records = query.sort != null and query.sort.?.column != .field;

    if (query.type_ids.len != 1 or walks_records) {
        return false;
    }

    for (query.filters) |filter| {
        const equal = filter.operator == .is or filter.operator == .any_of;

        if (equal and !filter.membership) {
            return true;
        }
    }

    return false;
}

/// Records after an id, its value bound at `bind_index`, when the list reads by id.
fn write_after(writer: *std.Io.Writer, query: Query, bind_index: *u32) Error!void {
    std.debug.assert(bind_index.* > 0);

    if (query.after_id == null) {
        return;
    }

    writer.print(" AND r.id > ?{d}", .{bind_index.*}) catch return error.OutOfMemory;
    bind_index.* += 1;
}

/// Access: records with rows of their own or none (`own_access`), and for a reader, only
/// the records open to them, the two values bound from `bind_index` on.
fn write_access(writer: *std.Io.Writer, query: Query, bind_index: *u32) Error!void {
    std.debug.assert(bind_index.* > 0);
    std.debug.assert(query.reader_keys == null or query.access_live.len > 0);

    if (query.own_access) |own| {
        const clause: []const u8 = if (own)
            " AND EXISTS (SELECT 1 FROM access a WHERE a.target = r.id)"
        else
            " AND NOT EXISTS (SELECT 1 FROM access a WHERE a.target = r.id)";

        writer.writeAll(clause) catch return error.OutOfMemory;
    }

    if (query.reader_keys != null) {
        const keys = bind_index.*;
        const live = keys + 1;

        writer.print(" AND " ++ access_store.open_clause, .{ keys, live, keys + 2 }) catch {
            return error.OutOfMemory;
        };
        bind_index.* += 3;
    }
}

/// Which app's records: one app's (its name bound at `bind_index`), or the project's own.
fn write_app(writer: *std.Io.Writer, app: App, bind_index: u32) Error!void {
    std.debug.assert(bind_index > 0);

    switch (app) {
        .none => writer.writeAll(" AND r.app IS NULL") catch return error.OutOfMemory,
        .name => writer.print(" AND r.app = ?{d}", .{bind_index}) catch {
            return error.OutOfMemory;
        },
    }
}

/// The types read live only: their documents in a live status, every other type's in any.
fn write_live_types(writer: *std.Io.Writer, query: Query, bind_index: *u32) Error!void {
    std.debug.assert(query.live_type_ids.len <= type_ids_max);
    std.debug.assert(query.live_statuses.len <= statuses_filter_max);

    if (query.live_type_ids.len == 0) {
        return;
    }

    writer.writeAll(" AND (r.type_id NOT IN (") catch return error.OutOfMemory;
    try write_placeholders(writer, @intCast(query.live_type_ids.len), bind_index);
    writer.writeAll(")") catch return error.OutOfMemory;

    if (query.live_statuses.len > 0) {
        writer.writeAll(" OR r.status IN (") catch return error.OutOfMemory;
        try write_placeholders(writer, @intCast(query.live_statuses.len), bind_index);
        writer.writeAll(")") catch return error.OutOfMemory;
    }

    writer.writeAll(")") catch return error.OutOfMemory;
}

/// `?1, ?2, ?3`: one placeholder per item, from `bind_index` on, which moves past them.
fn write_placeholders(writer: *std.Io.Writer, count: u32, bind_index: *u32) Error!void {
    std.debug.assert(count > 0);
    std.debug.assert(bind_index.* > 0);

    for (0..count) |index| {
        const separator = if (index == 0) "" else ", ";
        writer.print("{s}?{d}", .{ separator, bind_index.* }) catch return error.OutOfMemory;
        bind_index.* += 1;
    }
}

/// A document by (or, excluded, not by) a user; a document nobody is recorded for never
/// matches an author and always counts as not by them.
fn write_author(
    writer: *std.Io.Writer,
    column: []const u8,
    author: ?Author,
    bind_index: *u32,
) Error!void {
    std.debug.assert(column.len > 0);
    std.debug.assert(bind_index.* > 0);

    const wanted = author orelse return;
    const index = bind_index.*;

    if (wanted.exclude) {
        const args = .{ column, column, index };
        writer.print(" AND (r.{s} IS NULL OR r.{s} <> ?{d})", args) catch return error.OutOfMemory;
    } else {
        writer.print(" AND r.{s} = ?{d}", .{ column, index }) catch return error.OutOfMemory;
    }

    bind_index.* += 1;
}

/// Binds every value the conditions take; answers the next placeholder's number.
fn bind_query(select: *db.Statement, query: Query) Error!u31 {
    std.debug.assert(query.type_ids.len > 0);
    std.debug.assert(query.limit <= list_max);

    var bind_index: u31 = 1;

    for (query.type_ids) |type_id| {
        try select.bind_text(bind_index, type_id);
        bind_index += 1;
    }

    if (query.statuses) |statuses| {
        for (statuses) |status| {
            try select.bind_text(bind_index, status);
            bind_index += 1;
        }
    }

    if (query.live_type_ids.len > 0) {
        for ([_][]const []const u8{ query.live_type_ids, query.live_statuses }) |list| {
            for (list) |text| {
                try select.bind_text(bind_index, text);
                bind_index += 1;
            }
        }
    }

    if (query.ids) |ids| {
        try select.bind_texts(bind_index, ids);
        bind_index += 1;
    }

    for (query.filters) |filter| {
        bind_index = try list_filters.bind(select, filter, bind_index);
    }

    if (query.search) |search| {
        try select.bind_text(bind_index, search);
        bind_index += 1;

        for (query.search_lookups) |lookup| {
            try select.bind_text(bind_index, lookup.field);
            try select.bind_text(bind_index + 1, lookup.fingerprint);
            bind_index += 2;
        }
    }

    for ([_]?Author{ query.created_by, query.updated_by }) |author| {
        if (author) |wanted| {
            try select.bind_text(bind_index, wanted.id);
            bind_index += 1;
        }
    }

    for (bounds_of(query)) |bound| {
        if (bound.value) |value| {
            try select.bind_int(bind_index, value);
            bind_index += 1;
        }
    }

    if (query.app) |app| {
        if (app == .name) {
            try select.bind_text(bind_index, app.name);
            bind_index += 1;
        }
    }

    if (query.reader_keys) |keys| {
        try select.bind_texts(bind_index, keys);
        try select.bind_texts(bind_index + 1, query.access_live);
        try select.bind_texts(bind_index + 2, query.access_opened);
        bind_index += 3;
    }

    if (query.after_id) |after| {
        try select.bind_text(bind_index, after);
        bind_index += 1;
    }

    return bind_index;
}
