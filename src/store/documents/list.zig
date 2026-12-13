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
    /// Orders the records this one leaves together, each within the ones before it.
    then: []const Then = &.{},
    /// Which records one statement reads: every one, sorted (`all`), or, on one type's live
    /// values, those holding a value in the values index's order (`valued`) or those without
    /// one by id (`missing`). Set by `list`, which reads the parts one after the other.
    part: Part = .all,
    /// With `missing`: the records without a value come from where they are kept
    /// (`record_empties`), in any status or in the list's only one. Set by `list`.
    kept: KeptApart = .no,

    pub const KeptApart = enum { no, any_status, one_status };
    pub const Then = struct {
        field: []const u8,
        column: Column = .field,
        descending: bool = false,
        missing_first: bool = false,
    };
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
    /// How a page is found when some condition keeps only a few of the records: the ones
    /// matching, then sorted (`gather`), or the list's order walked until enough match
    /// (`walk`). Set by `list`, which tries both (`raced`).
    way: Way = .gather,
    /// SQLite steps the first try of each way gets (`raced`).
    tried_for: u32 = race_steps_min,
    limit: u32 = 50,
    offset: u32 = 0,
};

pub const Way = enum { gather, walk };

/// Further fields a list is ordered by at most (`Sort.then`).
pub const then_max: u32 = 4;

/// How far into a list its page is still found by walking each type's and status's records
/// (`walk_arms`): past this the records are sorted.
const walk_depth_max: u32 = 2_000;

/// SQLite steps the first try of each way gets (`raced`): most pages take a few hundred.
const race_steps_min: u32 = 50_000;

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

        /// The same, its values stepped through (`write_steps_down`).
        const from_steps = " FROM steps CROSS JOIN " ++ values ++
            " o INDEXED BY record_values_lookup ON o.value = steps.x CROSS JOIN " ++ table ++
            " r ON r.id = o.record";
        const steps_values = "SELECT " ++ record_columns ++ from_steps ++ named_joins;
        const steps_values_latest = "SELECT " ++ record_columns ++ from_steps ++
            named_latest_joins;

        /// The same, each record reached from where the ones without the field are kept.
        const from_empties = " FROM record_empties e CROSS JOIN " ++ table ++
            " r ON r.id = e.record";
        const select_empties = "SELECT " ++ record_columns ++ from_empties ++ named_joins;
        const select_empties_latest = "SELECT " ++ record_columns ++ from_empties ++
            named_latest_joins;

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
        /// The owners of the texts a search matches: the full-text index, then each text.
        const matched = "SELECT s.record FROM " ++ tables.search ++ "_index CROSS JOIN " ++
            tables.search ++ " s ON s.id = " ++ tables.search ++ "_index.rowid WHERE " ++
            tables.search ++ "_index MATCH ?{d} AND s.slot = ";
        const list_search = " AND r.id IN (" ++ matched ++ "{s})";
        /// The same asked of the record `r` alone: its texts, each looked up in the index.
        const matches = "EXISTS (SELECT 1 FROM " ++ tables.search ++ " s CROSS JOIN " ++
            tables.search ++ "_index ON " ++ tables.search ++ "_index.rowid = s.id " ++
            "WHERE s.record = r.id AND " ++ tables.search ++ "_index MATCH ?{d} AND s.slot = ";
        const list_matches = " AND " ++ matches ++ "{s})";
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

            switch (query.way) {
                .gather => writer.print("(r.id IN (" ++ matched ++ slot ++ ")", .{at}) catch
                    return error.OutOfMemory,
                .walk => writer.print("(" ++ matches ++ slot ++ ")", .{at}) catch
                    return error.OutOfMemory,
            }

            // One type's live values are in the values index; any other copy is asked of
            // the record it belongs to.
            const indexed = query.way == .gather and query.type_ids.len == 1 and
                comptime std.mem.eql(u8, slot, live_slot);

            for (0..query.search_lookups.len) |index| {
                const field_at = at + 1 + 2 * @as(u32, @intCast(index));

                const args = .{ field_at, field_at + 1 };
                const held = "field = ?{d} AND value = ?{d} AND kind <> 'long' AND slot = " ++
                    slot ++ ")";

                if (indexed) {
                    writer.print(" OR r.id IN (SELECT record FROM " ++ values ++
                        " WHERE type_id = ?1 AND " ++ held, args) catch return error.OutOfMemory;
                } else {
                    writer.print(" OR EXISTS (SELECT 1 FROM " ++ values ++
                        " WHERE record = r.id AND " ++ held, args) catch return error.OutOfMemory;
                }
            }

            writer.writeAll(")") catch return error.OutOfMemory;
        }

        pub fn list(connection: *db.Db, arena: std.mem.Allocator, query: Query) Error![]Record {
            std.debug.assert(query.type_ids.len > 0 and query.type_ids.len <= type_ids_max);
            std.debug.assert(query.limit <= list_max);

            if (query.reader_keys != null and try all_open(connection, query)) {
                var open = query;

                open.reader_keys = null;

                return list(connection, arena, open);
            }

            if (!walkable(query)) {
                return list_sorted(connection, arena, query);
            }

            if (picky(query)) {
                return raced(connection, arena, query);
            }

            var walked = query;

            walked.way = .walk;

            return list_walked(connection, arena, walked);
        }

        /// The page found by one statement that sorts every record the conditions keep.
        pub fn list_sorted(
            connection: *db.Db,
            arena: std.mem.Allocator,
            query: Query,
        ) Error![]Record {
            std.debug.assert(query.type_ids.len > 0);
            std.debug.assert(query.limit <= list_max);

            const text = try build_list_sql(arena, query);
            var select = try connection.prepare_dynamic(text);
            defer select.finalize();

            return rows_of(&select, arena, query);
        }

        /// A page some condition narrows, found by whichever way ends first: the list's
        /// order walked until enough records match (fast when many do), or the matching
        /// records gathered and sorted (fast when few do). Which is which is not known
        /// before reading, so each is stopped after a share of work and tried again with
        /// more: never much more than the better way alone takes.
        fn raced(connection: *db.Db, arena: std.mem.Allocator, query: Query) Error![]Record {
            std.debug.assert(query.limit <= list_max);
            std.debug.assert(picky(query));

            defer connection.limit_work(null);

            var steps: u32 = query.tried_for;

            while (true) {
                // At the end whatever any read may do (`read_steps_max`), past which it
                // is refused.
                const last = steps >= connection.work_standing orelse std.math.maxInt(i32) / 16;

                for ([_]Way{ .gather, .walk }) |way| {
                    var tried = query;

                    tried.way = way;
                    connection.limit_work(if (last) null else steps);

                    const found = if (way == .walk)
                        list_walked(connection, arena, tried)
                    else
                        list_sorted(connection, arena, tried);

                    if (found) |records| {
                        connection.work_stopped = false;

                        return records;
                    } else |err| if (err != error.Interrupted or (last and way == .walk)) {
                        return err;
                    }
                }

                steps *= 4;
            }
        }

        /// Whether a page may be found by walking an index in the list's order: records (not
        /// terms), none named, not too deep in the list.
        pub fn walkable(query: Query) bool {
            std.debug.assert(query.type_ids.len > 0);

            if (comptime !std.mem.eql(u8, values, "record_values")) {
                return false;
            }

            if (query.ids != null or query.after_id != null) {
                return false;
            }

            if (query.sort != null) {
                return query.type_ids.len == 1;
            }

            const titled = query.order == .title_asc or query.order == .title_desc;

            return !titled or query.offset +| query.limit <= walk_depth_max;
        }

        /// A page found in order: one type's by a field or a record column, else each type's
        /// and status's first records, the page picked among them.
        pub fn list_walked(
            connection: *db.Db,
            arena: std.mem.Allocator,
            query: Query,
        ) Error![]Record {
            std.debug.assert(walkable(query));
            std.debug.assert(query.limit <= list_max);

            if (query.sort) |sort| {
                // A record's own column is the same in every copy.
                if (!query.latest or sort.column != .field) {
                    return list_parts(connection, arena, query);
                }

                if (try none_changed(connection, query)) {
                    var live = query;

                    live.latest = false;

                    return list_parts(connection, arena, live);
                }

                if (query.offset +| query.limit > walk_depth_max) {
                    return list_sorted(connection, arena, query);
                }

                return pick(connection, arena, query, try copies_first(connection, arena, query));
            }

            if (query.order == .title_asc or query.order == .title_desc) {
                return pick(connection, arena, query, try titles_first(connection, arena, query));
            }

            const arms = try arms_of(connection, arena, query);

            if (arms.len == 1) {
                return one_arm(connection, arena, query, arms[0]);
            }

            // Deep in a list of several, as many records as come before would be held.
            if (query.offset +| query.limit > walk_depth_max) {
                return list_sorted(connection, arena, query);
            }

            return pick(connection, arena, query, try times_first(connection, arena, query, arms));
        }

        /// Whether none of the one type's records has pending changes: each one's latest copy
        /// is then its live one.
        fn none_changed(connection: *db.Db, query: Query) Error!bool {
            std.debug.assert(query.latest);
            std.debug.assert(query.type_ids.len == 1);

            if (query.changed orelse false) {
                return false;
            }

            var changed = try connection.prepare("SELECT 1 FROM " ++ table ++
                " WHERE type_id = ?1 AND changed = 1 LIMIT 1");
            defer changed.finalize();

            try changed.bind_text(1, query.type_ids[0]);

            return !try changed.step();
        }

        /// The page among `ids`, which hold every record that may be on it.
        fn pick(
            connection: *db.Db,
            arena: std.mem.Allocator,
            query: Query,
            ids: []const []const u8,
        ) Error![]Record {
            std.debug.assert(walkable(query));
            std.debug.assert(query.ids == null);

            if (ids.len == 0) {
                return &.{};
            }

            var asked = query;

            asked.ids = ids;
            // The conditions are already met; asked again of these few, never gathered.
            asked.way = .walk;

            return list_sorted(connection, arena, asked);
        }

        /// One type's first records by a field's latest copy, as far as the page's end: the
        /// ones without pending changes walked by their live values, and the ones with
        /// some, sorted.
        fn copies_first(
            connection: *db.Db,
            arena: std.mem.Allocator,
            query: Query,
        ) Error![]const []const u8 {
            std.debug.assert(query.latest and query.sort != null);
            std.debug.assert(query.type_ids.len == 1);

            var ids: std.ArrayList([]const u8) = .empty;

            for ([_]bool{ false, true }) |changed| {
                if (query.changed != null and query.changed.? != changed) {
                    continue;
                }

                var asked = query;
                var left = query.offset +| query.limit;

                asked.changed = changed;
                asked.latest = changed;
                asked.offset = 0;

                while (left > 0) {
                    asked.limit = @min(left, list_max);

                    const rows = if (changed)
                        try list_sorted(connection, arena, asked)
                    else
                        try list_parts(connection, arena, asked);

                    for (rows) |row| {
                        ids.append(arena, row.id) catch return error.OutOfMemory;
                    }

                    if (rows.len < asked.limit) {
                        break;
                    }

                    asked.offset += asked.limit;
                    left -= asked.limit;
                }
            }

            return ids.items;
        }

        /// Each type's first records by title, as far as the page's end.
        fn titles_first(
            connection: *db.Db,
            arena: std.mem.Allocator,
            query: Query,
        ) Error![]const []const u8 {
            std.debug.assert(query.order == .title_asc or query.order == .title_desc);
            std.debug.assert(query.sort == null);

            const descending = query.order == .title_desc;
            var ids: std.ArrayList([]const u8) = .empty;

            for (query.type_ids) |type_id| {
                var asked = query;

                asked.type_ids = &.{type_id};

                const field = try title_field_of(connection, arena, type_id);

                // A record without a title sorts before every title, as null does.
                asked.sort = if (field.len > 0) .{
                    .field = field,
                    .descending = descending,
                    .missing_first = !descending,
                } else .{
                    .field = "",
                    .column = .id,
                };

                if (query.latest and field.len > 0) {
                    const found = try copies_first(connection, arena, asked);

                    ids.appendSlice(arena, found) catch return error.OutOfMemory;
                    continue;
                }

                var left = query.offset +| query.limit;

                asked.offset = 0;

                while (left > 0) {
                    asked.limit = @min(left, list_max);

                    const rows = try list_parts(connection, arena, asked);

                    for (rows) |row| {
                        ids.append(arena, row.id) catch return error.OutOfMemory;
                    }

                    if (rows.len < asked.limit) {
                        break;
                    }

                    asked.offset += asked.limit;
                    left -= asked.limit;
                }
            }

            return ids.items;
        }

        fn title_field_of(
            connection: *db.Db,
            arena: std.mem.Allocator,
            type_id: []const u8,
        ) Error![]const u8 {
            std.debug.assert(type_id.len > 0);

            var select = try connection.prepare("SELECT coalesce(" ++ title_of ++ ", '') FROM " ++
                tables.definitions ++ " t WHERE t.id = ?1");
            defer select.finalize();

            try select.bind_text(1, type_id);

            if (!try select.step()) {
                return "";
            }

            return (try select.read(struct {
                field: []const u8,
            }, arena)).field;
        }

        /// One type's records in one status, walked in the order of the list.
        const Arm = struct {
            type_id: []const u8,
            status: []const u8,
        };

        /// The first records of the whole list by when they were made or last saved, as far
        /// as the page's end: each type's in each status read from its own index, no
        /// further than where the ones already found leave no room.
        fn times_first(
            connection: *db.Db,
            arena: std.mem.Allocator,
            query: Query,
            arms: []const Arm,
        ) Error![]const []const u8 {
            std.debug.assert(query.sort == null);
            std.debug.assert(query.offset +| query.limit <= walk_depth_max);

            if (arms.len == 0) {
                return &.{};
            }

            var asked = of_arm(query, &arms[0]);
            var sql: std.Io.Writer.Allocating = .init(arena);

            // As many of each as the page ends at: they may all be its.
            try write_arm(&sql.writer, asked, query.offset +| query.limit, 0);

            var select = try connection.prepare_dynamic(sql.written());
            defer select.finalize();

            var first: First = .{
                .order = query.order,
                .wanted = query.offset +| query.limit,
            };

            for (arms) |*arm| {
                asked = of_arm(query, arm);
                select.reset();
                _ = try bind_query(&select, asked);

                while (try select.step()) {
                    const row = try select.read(First.Row, arena);

                    if (!try first.add(arena, row)) {
                        break;
                    }
                }
            }

            return first.ids(arena);
        }

        /// The list kept to one type and status.
        fn of_arm(query: Query, arm: *const Arm) Query {
            std.debug.assert(query.sort == null or query.sort.?.part == .missing);
            std.debug.assert(arm.status.len > 0);

            var asked = query;

            asked.type_ids = (&arm.type_id)[0..1];
            asked.statuses = (&arm.status)[0..1];
            asked.live_type_ids = &.{};
            asked.live_statuses = &.{};

            return asked;
        }

        /// A page of a list whose records are all of one type and status: at its offset in
        /// the index, however deep, nothing sorted and only the page's records read.
        fn one_arm(
            connection: *db.Db,
            arena: std.mem.Allocator,
            query: Query,
            arm: Arm,
        ) Error![]Record {
            std.debug.assert(query.sort == null);
            std.debug.assert(query.limit <= list_max);

            const asked = of_arm(query, &arm);
            var sql: std.Io.Writer.Allocating = .init(arena);

            try write_arm(&sql.writer, asked, query.limit, query.offset);

            var select = try connection.prepare_dynamic(sql.written());
            defer select.finalize();

            _ = try bind_query(&select, asked);

            var ids: std.ArrayList([]const u8) = .empty;

            while (try select.step()) {
                const row = try select.read(First.Row, arena);

                ids.append(arena, row.id) catch return error.OutOfMemory;
            }

            var page = query;

            page.offset = 0;

            return pick(connection, arena, page, ids.items);
        }

        /// The statement one arm is walked by.
        fn write_arm(
            writer: *std.Io.Writer,
            query: Query,
            limit: u32,
            offset: u32,
        ) Error!void {
            std.debug.assert(query.type_ids.len == 1);
            std.debug.assert(query.statuses != null and query.statuses.?.len == 1);

            const made = query.order == .created_asc or query.order == .created_desc;
            const ascending = query.order == .created_asc or query.order == .updated_asc;
            const column = if (made) "created_at" else "updated_at";
            const direction = if (ascending) "" else " DESC";

            writer.print("SELECT r.id, r.status, r.{s} FROM {s} r INDEXED BY {s}_{s} WHERE ", .{
                column,
                table,
                table,
                if (made) "made" else "list",
            }) catch return error.OutOfMemory;
            _ = try write_conditions(writer, query);
            writer.print(" ORDER BY r.{s}{s}, r.id{s} LIMIT {d} OFFSET {d}", .{
                column,
                direction,
                direction,
                limit,
                offset,
            }) catch return error.OutOfMemory;
        }

        /// The types and statuses a list reads, of those any record is in (`record_statuses`).
        fn arms_of(connection: *db.Db, arena: std.mem.Allocator, query: Query) Error![]const Arm {
            std.debug.assert(query.type_ids.len > 0);

            var select = try connection.prepare("SELECT type_id, status FROM record_statuses " ++
                "WHERE type_id = ?1 AND n > 0 ORDER BY status");
            defer select.finalize();

            var arms: std.ArrayList(Arm) = .empty;

            for (query.type_ids) |type_id| {
                select.reset();
                try select.bind_text(1, type_id);

                while (try select.step()) {
                    const arm = try select.read(Arm, arena);

                    if (reads_status(query, arm.type_id, arm.status)) {
                        arms.append(arena, arm) catch return error.OutOfMemory;
                    }
                }
            }

            return arms.items;
        }

        /// A page of a list ordered by a field, read in two parts, each from its own
        /// statement: the records holding a value, walked in the values index's order, and
        /// those without one, by id; `missing_first` puts the second before the first. Each
        /// reads only up to the page's end, however many records the type has; a part is
        /// counted only when the page starts past its end.
        fn list_parts(connection: *db.Db, arena: std.mem.Allocator, query: Query) Error![]Record {
            std.debug.assert(query.sort != null and query.type_ids.len == 1);
            std.debug.assert(query.sort.?.part == .all);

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

                const apart = part == .missing and try any_valued(connection, query);

                if (apart) {
                    asked.sort.?.kept = .any_status;
                }

                const rows = if (apart)
                    try list_missing(connection, arena, asked)
                else
                    try list_sorted(connection, arena, asked);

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

        /// A page of the records without the field the list is ordered by, by id, from where
        /// they are kept (`record_empties`): each status's read in order as far as the page
        /// ends, the page picked among them.
        fn list_missing(connection: *db.Db, arena: std.mem.Allocator, query: Query) Error![]Record {
            std.debug.assert(query.sort.?.part == .missing);
            std.debug.assert(query.sort.?.kept == .any_status);

            // Put in order by its further fields, every one is read.
            if (query.sort.?.then.len > 0) {
                return list_sorted(connection, arena, query);
            }

            const arms = try arms_of(connection, arena, query);

            if (arms.len == 1) {
                var asked = of_arm(query, &arms[0]);

                asked.sort.?.kept = .one_status;

                return list_sorted(connection, arena, asked);
            }

            var ids: std.ArrayList([]const u8) = .empty;

            for (arms) |*arm| {
                var asked = of_arm(query, arm);

                asked.sort.?.kept = .one_status;
                try missing_first(connection, arena, asked, query.offset +| query.limit, &ids);
            }

            std.mem.sort([]const u8, ids.items, {}, earlier);

            const end = @min(ids.items.len, query.offset +| query.limit);
            var page = query;

            page.offset = 0;
            page.sort.?.part = .all;
            page.sort.?.kept = .no;

            return pick(connection, arena, page, ids.items[@min(query.offset, end)..end]);
        }

        fn earlier(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }

        /// The ids of one status's first `most` records without the field, by id.
        fn missing_first(
            connection: *db.Db,
            arena: std.mem.Allocator,
            query: Query,
            most: u32,
            ids: *std.ArrayList([]const u8),
        ) Error!void {
            std.debug.assert(query.sort.?.kept == .one_status);
            std.debug.assert(query.sort.?.then.len == 0);

            var conditions: std.Io.Writer.Allocating = .init(arena);
            const field = try write_conditions(&conditions.writer, query);
            var sql: std.Io.Writer.Allocating = .init(arena);

            sql.writer.print("SELECT r.id" ++ from_empties ++ " WHERE e.type_id = ?1 " ++
                "AND e.status = ?2 AND e.field = ?{d} AND {s} ORDER BY e.record LIMIT {d}", .{
                field,
                conditions.written(),
                most,
            }) catch return error.OutOfMemory;

            var select = try connection.prepare_dynamic(sql.written());
            defer select.finalize();

            _ = try rows_bound(&select, query);

            while (try select.step()) {
                const row = try select.read(struct {
                    id: []const u8,
                }, arena);

                ids.append(arena, row.id) catch return error.OutOfMemory;
            }
        }

        /// Whether any record of the list's type has ever held the field it is ordered by:
        /// the ones without it are then kept (`record_empties`). Not for a reference.
        fn any_valued(connection: *db.Db, query: Query) Error!bool {
            std.debug.assert(query.type_ids.len == 1);

            var select = try connection.prepare(
                "SELECT 1 FROM record_counts WHERE type_id = ?1 AND field = ?2 " ++
                    "AND field NOT GLOB '*[.@~]*'",
            );
            defer select.finalize();

            try select.bind_text(1, query.type_ids[0]);
            try select.bind_text(2, query.sort.?.field);

            return select.step();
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

        /// How many records one part of a walked list (`list_parts`) holds.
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

            var next = try bind_query(select, query);

            if (query.sort != null and query.after_id == null and query.sort.?.column == .field) {
                try select.bind_text(next, query.sort.?.field);
                next += 1;
            }

            if (query.sort != null and query.after_id == null) {
                for (query.sort.?.then) |then| {
                    if (then.column == .field) {
                        try select.bind_text(next, then.field);
                        next += 1;
                    }
                }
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

        /// The ids of the records the conditions keep, in order, at most `limit`: for a
        /// reader of them all, a page at a time, the conditions asked once.
        pub fn ids_of(
            connection: *db.Db,
            arena: std.mem.Allocator,
            query: Query,
            limit: u32,
        ) Error![]const []const u8 {
            std.debug.assert(limit > 0);
            std.debug.assert(query.type_ids.len > 0);

            var sql: std.Io.Writer.Allocating = .init(arena);

            sql.writer.writeAll("SELECT r.id FROM " ++ table ++ " r WHERE ") catch {
                return error.OutOfMemory;
            };
            _ = try write_conditions(&sql.writer, query);
            sql.writer.print(" ORDER BY r.id LIMIT {d}", .{limit}) catch return error.OutOfMemory;

            var select = try connection.prepare_dynamic(sql.written());
            defer select.finalize();

            _ = try bind_query(&select, query);

            var ids: std.ArrayList([]const u8) = .empty;

            while (try select.step()) {
                const row = try select.read(struct {
                    id: []const u8,
                }, arena);

                ids.append(arena, row.id) catch return error.OutOfMemory;
            }

            return ids.items;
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

            if (try count_at_once(connection, arena, query)) |known| {
                return known;
            }

            if (query.reader_keys != null) {
                var every = query;

                every.reader_keys = null;

                if (try count_at_once(connection, arena, every) != null) {
                    return count_open(connection, arena, query);
                }
            }

            return count_each(connection, arena, query);
        }

        /// How many records a reader may read, the list narrowed by nothing else: a type's
        /// own number when its records are open by default, with the ones whose own rows
        /// say otherwise taken out, and those they open added. Only records with rows of
        /// their own are read.
        fn count_open(connection: *db.Db, arena: std.mem.Allocator, query: Query) Error!u32 {
            std.debug.assert(query.reader_keys != null);
            std.debug.assert(query.ids == null);

            var total: u32 = 0;

            for (query.type_ids) |*type_id| {
                var asked = query;

                asked.type_ids = type_id[0..1];

                if (try all_open(connection, asked)) {
                    asked.reader_keys = null;
                    total += try count_kept(connection, arena, asked);
                    continue;
                }

                // A field's person or a rule may open any record of the type.
                if (try access_store.type_asks_each(connection, type_id.*)) {
                    total += try count_each(connection, arena, asked);
                    continue;
                }

                asked.own_access = true;
                total += try count_each(connection, arena, asked);

                if (try access_store.type_opens(connection, type_id.*, query.reader_keys.?)) {
                    asked.reader_keys = null;

                    const own = try count_each(connection, arena, asked);

                    asked.own_access = null;
                    total += try count_kept(connection, arena, asked) - own;
                }
            }

            return total;
        }

        /// Whether the reader may read every record of the list's types: each open to them
        /// by default, and no record with rows of its own.
        fn all_open(connection: *db.Db, query: Query) Error!bool {
            std.debug.assert(query.reader_keys != null);
            std.debug.assert(query.type_ids.len <= type_ids_max);

            for (query.type_ids) |type_id| {
                if (try access_store.type_has_rows(connection, type_id) or
                    !try access_store.type_opens(connection, type_id, query.reader_keys.?))
                {
                    return false;
                }
            }

            return true;
        }

        /// `count` by going through the records the conditions keep.
        fn count_each(connection: *db.Db, arena: std.mem.Allocator, query: Query) Error!u32 {
            std.debug.assert(query.type_ids.len > 0);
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

        /// `count` when it is known without counting; null when some condition narrows it.
        pub fn count_at_once(
            connection: *db.Db,
            arena: std.mem.Allocator,
            query: Query,
        ) Error!?u32 {
            std.debug.assert(query.type_ids.len > 0);

            if (comptime !std.mem.eql(u8, table, "records")) {
                return null;
            }

            const narrowed = picky(query) or query.ids != null or query.after_id != null;

            return if (narrowed) null else try count_kept(connection, arena, query);
        }

        /// The same when the list has no condition but its types and statuses: how many
        /// records are in each is kept (`record_statuses`), none read.
        fn count_kept(connection: *db.Db, arena: std.mem.Allocator, query: Query) Error!u32 {
            std.debug.assert(query.type_ids.len > 0);
            std.debug.assert(!picky(query));

            var select = try connection.prepare("SELECT status, n AS count FROM record_statuses " ++
                "WHERE type_id = ?1");
            defer select.finalize();

            var total: i64 = 0;

            for (query.type_ids) |type_id| {
                select.reset();
                try select.bind_text(1, type_id);

                while (try select.step()) {
                    const row = try select.read(struct {
                        status: []const u8,
                        count: i64,
                    }, arena);

                    if (reads_status(query, type_id, row.status)) {
                        total += row.count;
                    }
                }
            }

            return @intCast(@max(0, total));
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
                    .updated_desc => " ORDER BY r.updated_at DESC, r.id DESC",
                    .updated_asc => " ORDER BY r.updated_at, r.id",
                    .created_desc => " ORDER BY r.created_at DESC, r.id DESC",
                    .created_asc => " ORDER BY r.created_at, r.id",
                    .status_asc => " ORDER BY r.status, r.updated_at DESC, r.id DESC",
                    .status_desc => " ORDER BY r.status DESC, r.updated_at DESC, r.id DESC",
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
            const after = if (sort.column == .field) field + 1 else field;
            const then = try then_text(arena, sort, slot, after);
            // A count of a part (`count_part`) reads it whole.
            var window_buffer: [64]u8 = undefined;
            const counted = sort.part != .all and query.limit == 0;
            const window = if (counted) "" else std.fmt.bufPrint(
                &window_buffer,
                " LIMIT {d} OFFSET {d}",
                .{ @min(query.limit, list_max), query.offset },
            ) catch unreachable;

            if (sort.column != .field) {
                const keys = column_keys(sort.column, sort.descending);
                // Ids are all different: nothing is left to order by after one.
                const rest = if (sort.column == .id)
                    ""
                else
                    std.fmt.allocPrint(arena, "{s}, r.id", .{then}) catch return error.OutOfMemory;

                if (query.way == .gather) {
                    writer.print("{s} WHERE {s} ORDER BY {s}{s}{s}", .{
                        head,
                        conditions.written(),
                        keys,
                        rest,
                        window,
                    }) catch return error.OutOfMemory;

                    return;
                }

                if (sort.descending and sort.column != .id and then.len == 0) {
                    return write_times_down(writer, query, sort, conditions.written(), window);
                }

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
                    rest,
                    window,
                }) catch return error.OutOfMemory;

                return;
            }

            switch (sort.part) {
                .all => writer.print("{s} LEFT JOIN {s} o ON o.record = r.id AND o.ordinal = 0 " ++
                    "AND o.field = ?{d} AND o.slot = {s} WHERE {s} ORDER BY o.value IS NULL{s}, " ++
                    "o.value{s}{s}, r.id{s}", .{
                    head,
                    values,
                    field,
                    slot,
                    conditions.written(),
                    missing,
                    direction,
                    then,
                    window,
                }) catch return error.OutOfMemory,
                // From the values index (`record_values_lookup`: type, field, value, record,
                // live values but long text), in its order: the page's rows are the first
                // ones read. `CROSS JOIN` keeps the values the outer loop.
                .valued => if (sort.descending and then.len == 0) try write_steps_down(writer, .{
                    .head = if (query.latest) steps_values_latest else steps_values,
                    .field = field,
                    .conditions = conditions.written(),
                    .window = window,
                }) else writer.print("{s} WHERE o.type_id = ?1 AND o.field = ?{d} " ++
                    "AND o.slot = 'live' AND o.kind <> 'long' AND o.ordinal = 0 AND {s} " ++
                    "ORDER BY o.value{s}{s}, o.record{s}", .{
                    if (query.latest) select_values_latest else select_values,
                    field,
                    conditions.written(),
                    direction,
                    then,
                    window,
                }) catch return error.OutOfMemory,
                .missing => if (sort.kept != .no) writer.print("{s} WHERE e.type_id = ?1 " ++
                    "AND e.field = ?{d}{s} AND {s} ORDER BY {s}e.record{s}", .{
                    if (query.latest) select_empties_latest else select_empties,
                    field,
                    if (sort.kept == .one_status) " AND e.status = ?2" else "",
                    conditions.written(),
                    if (then.len == 0) "" else std.fmt.allocPrint(arena, "{s}, ", .{
                        then[2..],
                    }) catch return error.OutOfMemory,
                    window,
                }) catch return error.OutOfMemory else writer.print("{s} WHERE {s} " ++
                    "AND NOT EXISTS (SELECT 1 FROM {s} o " ++
                    "WHERE o.record = r.id AND o.slot = 'live' AND o.field = ?{d} " ++
                    "AND o.ordinal = 0) ORDER BY {s}r.id{s}", .{
                    if (query.latest)
                        comptime select_in_order("records_by_id", true)
                    else
                        comptime select_in_order("records_by_id", false),
                    conditions.written(),
                    values,
                    field,
                    if (then.len == 0) "" else std.fmt.allocPrint(arena, "{s}, ", .{
                        then[2..],
                    }) catch return error.OutOfMemory,
                    window,
                }) catch return error.OutOfMemory,
            }
        }

        /// What a list is ordered by after its first field (`Sort.then`), each a term of
        /// `ORDER BY` with its comma before it, the fields bound from `bind_index` on. Only
        /// the records the first field leaves together are sorted by them.
        fn then_text(
            arena: std.mem.Allocator,
            sort: Sort,
            slot: []const u8,
            bind_index: u32,
        ) Error![]const u8 {
            std.debug.assert(sort.then.len <= then_max);
            std.debug.assert(bind_index > 1);

            var text: std.Io.Writer.Allocating = .init(arena);
            var next = bind_index;

            for (sort.then) |then| {
                if (then.column != .field) {
                    const keys = column_keys(then.column, then.descending);

                    text.writer.print(", {s}", .{keys}) catch return error.OutOfMemory;
                    continue;
                }

                const held = std.fmt.allocPrint(arena, "(SELECT k.value FROM {s} k WHERE " ++
                    "k.record = r.id AND k.slot = {s} AND k.field = ?{d} AND k.ordinal = 0)", .{
                    values, slot, next,
                }) catch return error.OutOfMemory;

                text.writer.print(", {s} IS NULL{s}, {s}{s}", .{
                    held, if (then.missing_first) " DESC" else "",
                    held, if (then.descending) " DESC" else "",
                }) catch return error.OutOfMemory;
                next += 1;
            }

            return text.written();
        }

        /// A record's own column in the order a query reads it.
        fn column_keys(column: Sort.Column, descending: bool) []const u8 {
            std.debug.assert(column != .field);

            return switch (column) {
                .field => unreachable,
                .id => if (descending) "r.id DESC" else "r.id",
                .created => if (descending)
                    "r.created_at / 1000 DESC, r.created_at % 1000 = 0 DESC, " ++
                        "r.created_at % 1000 DESC"
                else
                    "r.created_at / 1000, r.created_at % 1000 = 0, r.created_at % 1000",
                .updated => if (descending)
                    "r.updated_at / 1000 DESC, r.updated_at % 1000 = 0 DESC, " ++
                        "r.updated_at % 1000 DESC"
                else
                    "r.updated_at / 1000, r.updated_at % 1000 = 0, r.updated_at % 1000",
            };
        }

        /// The records by when they were made or last saved, the latest first and by id
        /// within one moment, each moment stepped to from the one after it
        /// (`write_steps_down`): a write over many records gives them all the same one.
        fn write_times_down(
            writer: *std.Io.Writer,
            query: Query,
            sort: Sort,
            conditions: []const u8,
            window: []const u8,
        ) Error!void {
            std.debug.assert(sort.descending);
            std.debug.assert(sort.column == .created or sort.column == .updated);

            switch (sort.column) {
                inline .created, .updated => |column| {
                    const name = if (column == .created) "created" else "updated";
                    const at = name ++ "_at";
                    const index = " INDEXED BY records_by_" ++ name;
                    const down = " ORDER BY " ++ at ++ " / 1000 DESC, " ++ at ++
                        " % 1000 = 0 DESC, " ++ at ++ " % 1000 DESC LIMIT 1)";
                    const steps = ", steps(x) AS (SELECT (SELECT " ++ at ++ " FROM " ++ table ++
                        index ++ " WHERE type_id = ?1" ++ down ++ " UNION ALL SELECT (SELECT " ++
                        at ++ " FROM " ++ table ++ index ++ " WHERE type_id = ?1 AND (" ++ at ++
                        " / 1000, " ++ at ++ " % 1000 = 0, " ++ at ++ " % 1000) < " ++
                        "(steps.x / 1000, steps.x % 1000 = 0, steps.x % 1000)" ++ down ++
                        " FROM steps WHERE x IS NOT NULL) ";
                    const from = "SELECT " ++ record_columns ++ " FROM steps CROSS JOIN " ++
                        table ++ " r" ++ index ++ " ON r." ++ at ++ " / 1000 = steps.x / 1000 " ++
                        "AND (r." ++ at ++ " % 1000 = 0) = (steps.x % 1000 = 0) " ++
                        "AND r." ++ at ++ " % 1000 = steps.x % 1000 CROSS JOIN named n " ++
                        "ON n.id = r.type_id ";

                    writer.writeAll(steps) catch return error.OutOfMemory;
                    const live = comptime from ++ joins(live_slot, "n.title_field", "n.slug_field");
                    const latest = comptime from ++
                        joins(latest_slot, "n.title_field", "n.slug_field");

                    writer.writeAll(if (query.latest) latest else live) catch {
                        return error.OutOfMemory;
                    };
                },
                else => unreachable,
            }

            writer.print(" WHERE {s}{s}", .{ conditions, window }) catch return error.OutOfMemory;
        }

        const StepsDown = struct {
            head: []const u8,
            field: u32,
            conditions: []const u8,
            window: []const u8,
        };

        /// The records holding a value, the greatest value first and by id within one: each
        /// distinct value is stepped to from the one above it (`steps`), then its records
        /// read by id. The index alone, read backwards, gives ids backwards too, and
        /// sorting them would read every record sharing a value.
        fn write_steps_down(writer: *std.Io.Writer, down: StepsDown) Error!void {
            std.debug.assert(down.field > 1);
            std.debug.assert(down.conditions.len > 0);

            // `write_named` began the list of `WITH`.
            writer.print(", steps(x) AS (SELECT (SELECT max(value) FROM {s} " ++
                "INDEXED BY record_values_lookup WHERE type_id = ?1 AND field = ?{d} " ++
                "AND slot = 'live' AND kind <> 'long') UNION ALL SELECT (SELECT d.value " ++
                "FROM {s} d INDEXED BY record_values_lookup WHERE d.type_id = ?1 " ++
                "AND d.field = ?{d} AND d.slot = 'live' AND d.kind <> 'long' " ++
                "AND d.value < steps.x ORDER BY d.value DESC LIMIT 1) FROM steps " ++
                "WHERE x IS NOT NULL) {s} WHERE o.type_id = ?1 AND o.field = ?{d} " ++
                "AND o.slot = 'live' AND o.kind <> 'long' AND o.ordinal = 0 AND {s}{s}", .{
                values,
                down.field,
                values,
                down.field,
                down.head,
                down.field,
                down.conditions,
                down.window,
            }) catch return error.OutOfMemory;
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

            // Walked, each record is asked for its own value; else the values are gathered.
            const one_type = query.type_ids.len == 1 and query.way == .gather;

            // Found first by what an index holds, then asked of the copy each is read in.
            if (one_type and FieldFilters.indexed(filter) and query.ids == null) {
                FieldFilters.write_found(writer, filter, bind_index) catch {
                    return error.OutOfMemory;
                };
            }

            if (!query.latest) {
                return FieldFilters.write(writer, filter, live_slot, one_type, bind_index);
            }

            writer.writeAll(" AND (r.changed = 0") catch return error.OutOfMemory;
            try FieldFilters.write(writer, filter, live_slot, one_type, bind_index);
            writer.writeAll(" OR r.changed = 1") catch return error.OutOfMemory;
            try FieldFilters.write(writer, filter, pending_slot, one_type, bind_index);
            writer.writeAll(")") catch return error.OutOfMemory;
        }

        /// Records with pending changes, or without.
        fn write_changed(writer: *std.Io.Writer, query: Query) Error!void {
            std.debug.assert(query.type_ids.len > 0);

            if (query.changed) |changed| {
                if (changed) {
                    // Few have pending changes: found from their own index.
                    writer.writeAll(" AND r.changed = 1 AND r.id IN (SELECT c.id FROM " ++ table ++
                        " c INDEXED BY " ++ table ++ "_changed WHERE c.changed = 1 " ++
                        "AND c.type_id IN (") catch return error.OutOfMemory;

                    var type_index: u32 = 1;

                    try write_placeholders(writer, @intCast(query.type_ids.len), &type_index);
                    writer.writeAll("))") catch return error.OutOfMemory;
                } else {
                    writer.writeAll(" AND r.changed = 0") catch return error.OutOfMemory;
                }
            }
        }

        /// The words searched for, bound from `bind_index` on, which moves past them.
        fn write_search(writer: *std.Io.Writer, query: Query, bind_index: *u32) Error!void {
            std.debug.assert(bind_index.* > 1);

            // Found first in the index, then asked of the copy each is read in.
            if (gathers_search(query)) {
                writer.print(" AND r.id IN (SELECT s.record FROM " ++ tables.search ++
                    "_index CROSS JOIN " ++ tables.search ++ " s ON s.id = " ++ tables.search ++
                    "_index.rowid WHERE " ++ tables.search ++ "_index MATCH ?{d})", .{
                    bind_index.*,
                }) catch return error.OutOfMemory;
            }

            if (query.search != null and query.search_lookups.len > 0) {
                try write_search_or_lookups(writer, query, bind_index.*);
                bind_index.* += 1 + 2 * @as(u32, @intCast(query.search_lookups.len));
            } else if (query.search != null) {
                switch (query.way) {
                    .gather => try write_slotted(writer, query, list_search, .{bind_index.*}),
                    .walk => try write_slotted(writer, query, list_matches, .{bind_index.*}),
                }
                bind_index.* += 1;
            }
        }

        /// Every condition on `r`, with placeholders numbered as `bind_query` binds them;
        /// answers the next placeholder's number.
        fn write_conditions(writer: *std.Io.Writer, query: Query) Error!u32 {
            std.debug.assert(query.type_ids.len > 0);
            std.debug.assert(query.type_ids.len <= type_ids_max);

            var bind_index: u32 = 1;
            // `+`: one type's records holding a value start from the values index (`looked_up`).
            // Records named by id are found by it, never among all of their type.
            // A record reached from its value in the field a list is ordered by, too.
            // Or from where the ones without one are kept.
            const reached = query.sort != null and query.sort.?.column == .field and
                (query.sort.?.part == .valued or query.sort.?.kept != .no);
            const named = looked_up(query) or query.ids != null or (query.changed orelse false) or
                gathers_search(query) or reached;
            const head = if (named) "+r.type_id IN (" else "r.type_id IN (";

            writer.writeAll(head) catch return error.OutOfMemory;
            try write_placeholders(writer, @intCast(query.type_ids.len), &bind_index);
            writer.writeAll(")") catch return error.OutOfMemory;

            if (query.statuses) |statuses| {
                std.debug.assert(statuses.len <= statuses_filter_max);
                const status = if (named) " AND +r.status IN (" else " AND r.status IN (";

                writer.writeAll(status) catch return error.OutOfMemory;
                try write_placeholders(writer, @intCast(statuses.len), &bind_index);
                writer.writeAll(")") catch return error.OutOfMemory;
            }

            try write_live_types(writer, query, &bind_index);

            if (query.ids != null) {
                writer.print(list_ids, .{bind_index}) catch return error.OutOfMemory;
                bind_index += 1;
            }

            try write_changed(writer, query);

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

            try write_search(writer, query, &bind_index);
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

/// Whether a condition besides types and statuses narrows the list, to any number of records.
fn picky(query: Query) bool {
    std.debug.assert(query.type_ids.len > 0);

    const bounded = for (bounds_of(query)) |bound| {
        if (bound.value != null) {
            break true;
        }
    } else false;

    return bounded or query.filters.len > 0 or query.search != null or
        query.changed != null or query.requested != null or query.own_access != null or
        query.created_by != null or query.updated_by != null or query.app != null or
        query.reader_keys != null;
}

/// Whether a list reads one type's records in one status.
fn reads_status(query: Query, type_id: []const u8, status: []const u8) bool {
    std.debug.assert(type_id.len > 0);
    std.debug.assert(status.len > 0);

    if (query.statuses) |statuses| {
        if (!holds(statuses, status)) {
            return false;
        }
    }

    return !holds(query.live_type_ids, type_id) or holds(query.live_statuses, status);
}

fn holds(texts: []const []const u8, wanted: []const u8) bool {
    std.debug.assert(texts.len <= @max(type_ids_max, statuses_filter_max));

    for (texts) |text| {
        if (std.mem.eql(u8, text, wanted)) {
            return true;
        }
    }

    return false;
}

/// The first records of a list, picked out of several walks each in its order: never more
/// kept than twice what is wanted.
const First = struct {
    order: Order,
    wanted: u32,
    rows: std.ArrayList(Row) = .empty,
    /// Whether `rows` holds its first `wanted`, sorted.
    full: bool = false,

    const Row = struct {
        id: []const u8,
        status: []const u8,
        at: i64,
    };

    /// False when the row, and so every later one of its walk, comes after the wanted ones.
    fn add(first: *First, arena: std.mem.Allocator, row: Row) error{OutOfMemory}!bool {
        std.debug.assert(first.wanted > 0);

        if (first.full and !before(first.order, row, first.rows.items[first.wanted - 1])) {
            return false;
        }

        try first.rows.append(arena, row);

        if (first.rows.items.len >= 2 * first.wanted) {
            first.cut();
        }

        return true;
    }

    fn cut(first: *First) void {
        std.debug.assert(first.wanted > 0);

        std.mem.sort(Row, first.rows.items, first.order, before);

        if (first.rows.items.len >= first.wanted) {
            first.rows.shrinkRetainingCapacity(first.wanted);
            first.full = true;
        }
    }

    fn ids(first: *First, arena: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
        first.cut();

        std.debug.assert(first.rows.items.len <= first.wanted);

        const found = try arena.alloc([]const u8, first.rows.items.len);

        for (first.rows.items, found) |row, *id| {
            id.* = row.id;
        }

        return found;
    }

    /// The order `build_list_sql` writes for each.
    fn before(order: Order, left: Row, right: Row) bool {
        const statuses = std.mem.order(u8, left.status, right.status);

        switch (order) {
            .status_asc => if (statuses != .eq) return statuses == .lt,
            .status_desc => if (statuses != .eq) return statuses == .gt,
            else => {},
        }

        const times = std.math.order(left.at, right.at);
        const ascending = order == .created_asc or order == .updated_asc;
        const at = if (times == .eq) std.mem.order(u8, left.id, right.id) else times;

        std.debug.assert(order != .title_asc and order != .title_desc);

        return at == if (ascending) std.math.Order.lt else std.math.Order.gt;
    }
};

/// Whether a search's matches are gathered first: the words alone decide, not a lookup field.
fn gathers_search(query: Query) bool {
    std.debug.assert(query.search_lookups.len <= search_lookups_max);

    return query.search != null and query.search_lookups.len == 0 and query.way == .gather and
        query.ids == null;
}

/// Whether a filter finds its records through the values index: one type's records holding
/// a value, or one of a few, in a field. Never when the list walks a record column's own
/// index (`select_in_order`).
fn looked_up(query: Query) bool {
    std.debug.assert(query.filters.len <= filters_max);

    const walks_records = query.sort != null and query.sort.?.column != .field;

    if (query.type_ids.len != 1 or walks_records or query.way == .walk) {
        return false;
    }

    for (query.filters) |filter| {
        const found = switch (filter.operator) {
            .is, .any_of, .less, .more, .at_most, .at_least, .between, .within => true,
            .contains, .holds, .starts_with => true,
            else => false,
        };

        if (found) {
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
            " AND r.id IN (SELECT a.target FROM access a)"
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

test {
    _ = @import("list_tests.zig");
}
