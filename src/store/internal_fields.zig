//! `internal_record_fields`: every single value an internal record holds at its top, in
//! order, kept by triggers on `internal_records` (`schema.sql`). A query over a plugin's own
//! records finds and orders them here (`operations/record/query_dataset/internal_window.zig`)
//! and then reads only the ones it asks for, however many the collection holds.

const std = @import("std");
const db = @import("../lib/db.zig");
const records = @import("internal_records.zig");

const Scope = records.Scope;

/// Values order as a query orders them: numbers, then texts, then no before yes. A text
/// longer than `text_max` is counted (`internal_field_counts`), not kept.
const Rank = enum(u8) { number, text, boolean };

pub const text_max: u32 = 256;

pub const Value = union(enum) {
    number: f64,
    text: []const u8,
    boolean: bool,

    fn rank(value: Value) Rank {
        std.debug.assert(value != .text or value.text.len <= text_max);

        return switch (value) {
            .number => .number,
            .text => .text,
            .boolean => .boolean,
        };
    }
};

/// `contains`: a text holding the one given, whatever the case of its plain letters and
/// leaving dots out, as a query's `match` does.
pub const Operator = enum { equal, less, less_equal, greater, greater_equal, contains };

/// A record's field compared with a value of the same kind, or with any of several.
pub const Filter = struct {
    field: []const u8,
    operator: Operator = .equal,
    values: []const Value,
};

/// What a page is ordered by: a field, the moment a record was made, or (neither) its id.
pub const Order = struct {
    by: By = .id,
    field: []const u8 = "",
    descending: bool = false,
    /// Orders the records this one leaves together, each within the ones before it.
    then: []const Order = &.{},

    pub const By = enum { id, created, field };
};

pub const then_max: u32 = 3;
pub const filters_max: u32 = 8;
pub const values_max: u32 = 32;
/// The furthest a page may end.
pub const end_max: u32 = 50_000;

/// SQLite steps each way of finding a page gets on its first try, as a content list's.
const steps_first: u32 = 50_000;

const Way = enum { gather, walk };

/// Which records one statement reads, in an order by a field: those holding one value of it,
/// or the rest, by id; `every` when no record has ever held one. Any other order reads
/// every one (`valued`).
const Part = enum { valued, missing, every };

/// What a page is asked of.
pub const Asked = struct {
    scope: Scope,
    filters: []const Filter = &.{},
    order: Order = .{},
};

/// The first `end` of the scope's records every filter keeps, by id: in the order asked,
/// records the same in it by id; one without the field's value after the ones with it,
/// before them when reversed. Null when a value of the field is too long to be kept in order.
pub fn first(
    connection: *db.Db,
    arena: std.mem.Allocator,
    asked: Asked,
    end: u32,
) records.Error!?[]const []const u8 {
    std.debug.assert(end <= end_max);
    std.debug.assert(asked.filters.len <= filters_max);

    var ids: std.ArrayList([]const u8) = .empty;

    if (asked.order.by != .field) {
        try raced(connection, arena, asked, .valued, end, &ids);

        return ids.items;
    }

    const held = try held_by(connection, asked.scope, asked.order.field);

    if (held.long > 0) {
        return null;
    }

    const parts: []const Part = if (!held.known)
        &.{.every}
    else if (held.missing == 0)
        &.{.valued}
    else if (asked.order.descending)
        &.{ .missing, .valued }
    else
        &.{ .valued, .missing };

    for (parts) |part| {
        if (ids.items.len < end) {
            const left = end - @as(u32, @intCast(ids.items.len));

            try raced(connection, arena, asked, part, left, &ids);
        }
    }

    return ids.items;
}

const Held = struct {
    missing: i64,
    long: i64,
    /// Some record has held a value of the field: the ones without it are kept apart
    /// (`internal_record_empties`).
    known: bool,
};

/// Whether any of the scope's records holds a text in the field too long to be found by.
pub fn has_long(connection: *db.Db, scope: Scope, field: []const u8) records.Error!bool {
    return (try held_by(connection, scope, field)).long > 0;
}

/// How many of the scope's records hold no single value of the field, and how many one too
/// long to be in order: kept numbers.
fn held_by(connection: *db.Db, scope: Scope, field: []const u8) records.Error!Held {
    std.debug.assert(field.len > 0);

    const every: i64 = @intCast(try records.count(connection, scope, null));
    var select = try connection.prepare("SELECT n FROM internal_field_counts WHERE " ++
        "plugin = ?1 AND app = ?2 AND kind = ?3 AND field = ?4 AND long = ?5");
    defer select.finalize();

    var counted: [2]i64 = @splat(0);
    var known = false;

    for (&counted, 0..) |*n, long| {
        select.reset();
        try select.bind_text(1, scope.plugin);
        try select.bind_text(2, scope.app);
        try select.bind_text(3, scope.kind);
        try select.bind_text(4, field);
        try select.bind_int(5, @intCast(long));

        if (try select.step()) {
            n.* = select.read_int();
            known = true;
        }
    }

    return .{
        .known = known,
        .missing = every - counted[0] - counted[1],
        .long = counted[1],
    };
}

/// The matching records gathered and sorted, or the order walked until enough match,
/// whichever ends first: each stopped after a share of work and tried again with more.
fn raced(
    connection: *db.Db,
    arena: std.mem.Allocator,
    asked: Asked,
    part: Part,
    limit: u32,
    ids: *std.ArrayList([]const u8),
) records.Error!void {
    std.debug.assert(asked.filters.len <= filters_max);

    if (limit == 0) {
        return;
    }

    if (asked.filters.len == 0) {
        return read(connection, arena, asked, part, limit, .walk, ids);
    }

    defer connection.limit_work(null);

    const before = ids.items.len;
    var steps: u32 = steps_first;

    while (true) : (steps *= 4) {
        const last = steps >= connection.work_standing orelse std.math.maxInt(i32) / 16;

        for ([_]Way{ .gather, .walk }) |way| {
            connection.limit_work(if (last) null else steps);

            read(connection, arena, asked, part, limit, way, ids) catch |err| {
                if (err != error.Interrupted or (last and way == .walk)) {
                    return err;
                }

                ids.shrinkRetainingCapacity(before);
                continue;
            };

            connection.work_stopped = false;

            return;
        }
    }
}

fn read(
    connection: *db.Db,
    arena: std.mem.Allocator,
    asked: Asked,
    part: Part,
    limit: u32,
    way: Way,
    ids: *std.ArrayList([]const u8),
) records.Error!void {
    std.debug.assert(asked.order.by != .field or asked.order.field.len > 0);
    std.debug.assert(limit > 0);

    var sql: std.Io.Writer.Allocating = .init(arena);

    write_page(&sql.writer, asked, part, way) catch return error.OutOfMemory;
    sql.writer.print(" LIMIT {d}", .{limit}) catch return error.OutOfMemory;

    var select = try connection.prepare_dynamic(sql.written());
    defer select.finalize();

    try bind(&select, asked.scope, asked.filters);

    if (asked.order.by == .field) {
        try select.bind_text(4, asked.order.field);
    }

    for (asked.order.then, 0..) |then, index| {
        if (then.by == .field) {
            try select.bind_text(@intCast(5 + index), then.field);
        }
    }

    while (try select.step()) {
        const row = try select.read(struct {
            id: []const u8,
        }, arena);

        ids.append(arena, row.id) catch return error.OutOfMemory;
    }
}

/// The order a query gives the moment a record was made in, which it reads as text: the
/// second, the ones with milliseconds before the one without, the milliseconds.
const created = [_][]const u8{
    "r.created_at / 1000",
    "r.created_at % 1000 = 0",
    "r.created_at % 1000",
};

/// Filters' placeholders start here, after the scope's three, the order's field and the
/// fields it goes on by.
const bind_first: u32 = 5 + then_max;

fn write_page(
    writer: *std.Io.Writer,
    asked: Asked,
    part: Part,
    way: Way,
) error{WriteFailed}!void {
    std.debug.assert(asked.filters.len <= filters_max);

    const filters = asked.filters;
    const order = asked.order;
    const direction = if (order.descending) " DESC" else "";

    if (way == .walk and order.descending and order.then.len == 0 and part == .valued) {
        switch (order.by) {
            .id => {},
            .created => return write_times_down(writer, filters),
            .field => return write_values_down(writer, filters),
        }
    }

    switch (order.by) {
        .id => {
            try writer.writeAll("SELECT r.id FROM internal_records r " ++
                "INDEXED BY internal_records_walk WHERE ");
            try write_scope(writer, "r");
            try write_filters(writer, filters, "r.id", way);
            try writer.print(" ORDER BY r.id{s}", .{direction});
        },
        .created => {
            try writer.print("SELECT r.id FROM internal_records r {s} WHERE ", .{
                if (way == .walk) "INDEXED BY internal_records_created" else "",
            });
            try write_scope(writer, "r");
            try write_filters(writer, filters, "r.id", way);
            try writer.writeAll(" ORDER BY ");

            for (created, 0..) |key, index| {
                try writer.print("{s}{s}{s}", .{ if (index == 0) "" else ", ", key, direction });
            }

            try write_then(writer, order.then, "r.id");
        },
        .field => switch (part) {
            .every => {
                try writer.writeAll("SELECT r.id FROM internal_records r " ++
                    "INDEXED BY internal_records_walk WHERE ?4 = ?4 AND ");
                try write_scope(writer, "r");
                try write_filters(writer, filters, "r.id", way);
                try writer.writeAll(" ORDER BY NULL");
                try write_then(writer, order.then, "r.id");
            },
            .missing => {
                try writer.writeAll("SELECT e.record FROM internal_record_empties e WHERE ");
                try write_scope(writer, "e");
                try writer.writeAll(" AND e.field = ?4");
                try write_filters(writer, filters, "e.record", way);
                try writer.writeAll(" ORDER BY NULL");
                try write_then(writer, order.then, "e.record");
            },
            .valued => {
                try writer.writeAll("SELECT o.record FROM internal_record_fields o WHERE ");
                try write_scope(writer, "o");
                try writer.writeAll(" AND o.field = ?4");
                try write_filters(writer, filters, "o.record", way);
                try writer.print(" ORDER BY o.rank{s}, o.value{s}", .{ direction, direction });
                try write_then(writer, order.then, "o.record");
            },
        },
    }
}

/// The records holding a value of the field, the greatest first and by id within one: each
/// distinct value stepped to from the one above it, then its records read by id. The index
/// read backwards gives ids backwards too, and sorting them would read every record
/// sharing a value.
fn write_values_down(writer: *std.Io.Writer, filters: []const Filter) error{WriteFailed}!void {
    std.debug.assert(filters.len <= filters_max);

    const held = "FROM internal_record_fields d WHERE d.plugin = ?1 AND d.app = ?2 " ++
        "AND d.kind = ?3 AND d.field = ?4";
    const greatest = " ORDER BY d.rank DESC, d.value DESC LIMIT 1)";
    const below = " AND (d.rank, d.value) < (s.rank, s.value)" ++ greatest;

    try writer.writeAll("WITH RECURSIVE steps(rank, value) AS (SELECT " ++
        "(SELECT d.rank " ++ held ++ greatest ++ ", (SELECT d.value " ++ held ++ greatest ++
        " UNION ALL SELECT (SELECT d.rank " ++ held ++ below ++ ", (SELECT d.value " ++ held ++
        below ++ " FROM steps s WHERE s.rank IS NOT NULL) " ++
        "SELECT o.record FROM steps CROSS JOIN internal_record_fields o " ++
        "ON o.rank = steps.rank AND o.value = steps.value WHERE ");
    try write_scope(writer, "o");
    try writer.writeAll(" AND o.field = ?4");
    try write_filters(writer, filters, "o.record", .walk);
}

/// The records by when they were made, the latest first and by id within one moment, each
/// moment stepped to from the one after it (`write_values_down`).
fn write_times_down(writer: *std.Io.Writer, filters: []const Filter) error{WriteFailed}!void {
    std.debug.assert(filters.len <= filters_max);

    const held = "(SELECT d.created_at FROM internal_records d " ++
        "INDEXED BY internal_records_created WHERE d.plugin = ?1 AND d.app = ?2 AND d.kind = ?3";
    const latest = " ORDER BY d.created_at / 1000 DESC, d.created_at % 1000 = 0 DESC, " ++
        "d.created_at % 1000 DESC LIMIT 1)";

    try writer.writeAll("WITH RECURSIVE steps(x) AS (SELECT " ++ held ++ latest ++
        " UNION ALL SELECT " ++ held ++ " AND (d.created_at / 1000, d.created_at % 1000 = 0, " ++
        "d.created_at % 1000) < (s.x / 1000, s.x % 1000 = 0, s.x % 1000)" ++ latest ++
        " FROM steps s WHERE s.x IS NOT NULL) SELECT r.id FROM steps CROSS JOIN " ++
        "internal_records r INDEXED BY internal_records_created " ++
        "ON r.created_at / 1000 = steps.x / 1000 " ++
        "AND (r.created_at % 1000 = 0) = (steps.x % 1000 = 0) " ++
        "AND r.created_at % 1000 = steps.x % 1000 WHERE ");
    try write_scope(writer, "r");
    try write_filters(writer, filters, "r.id", .walk);
}

const ranked = "CASE j.type WHEN 'integer' THEN 0 WHEN 'real' THEN 0 WHEN 'text' THEN 1 " ++
    "WHEN 'true' THEN 2 WHEN 'false' THEN 2 ELSE 9 END";

/// The rest of an order, with its comma before it, and the record's id last: only the records
/// the first field leaves together are put in order by it.
fn write_then(
    writer: *std.Io.Writer,
    then: []const Order,
    id: []const u8,
) error{WriteFailed}!void {
    std.debug.assert(then.len <= then_max);

    for (then, 0..) |order, index| {
        const direction = if (order.descending) " DESC" else "";

        switch (order.by) {
            .id => {
                try writer.print(", {s}{s}", .{ id, direction });
                return;
            },
            .created => for (created) |key| {
                try writer.print(", (SELECT {s} FROM internal_records r WHERE r.id = {s}){s}", .{
                    key, id, direction,
                });
            },
            // From the record itself: its values in order are found by what they are. One
            // without a value comes after the ones with one.
            .field => for ([_][]const u8{ ranked, "j.atom" }) |wanted| {
                try writer.print(", coalesce((SELECT {s} FROM internal_records d, " ++
                    "json_each(d.document) j WHERE d.id = {s} AND j.key = ?{d}), 9){s}", .{
                    wanted, id, 5 + index, direction,
                });
            },
        }
    }

    try writer.print(", {s}", .{id});
}

fn write_scope(writer: *std.Io.Writer, table: []const u8) error{WriteFailed}!void {
    std.debug.assert(table.len == 1);

    try writer.print("{s}.plugin = ?1 AND {s}.app = ?2 AND {s}.kind = ?3", .{
        table, table, table,
    });
}

/// Each filter on the record `id`: one of the records its index range holds (`gather`), or
/// asked of the record alone (`walk`).
fn write_filters(
    writer: *std.Io.Writer,
    filters: []const Filter,
    id: []const u8,
    way: Way,
) error{WriteFailed}!void {
    std.debug.assert(id.len > 0);

    var index: u32 = bind_first;

    for (filters) |filter| {
        std.debug.assert(filter.values.len > 0 and filter.values.len <= values_max);

        if (way == .walk) {
            try write_asked(writer, filter, id, &index);
            continue;
        }

        try writer.print(" AND {s} IN (SELECT f.record FROM internal_record_fields f WHERE ", .{
            id,
        });
        try write_test(writer, filter, &index);
        try writer.writeAll(")");
    }
}

/// A filter asked of one record, `id`: a value looked up with it, a range read from its
/// document, which its index would go through whole.
fn write_asked(
    writer: *std.Io.Writer,
    filter: Filter,
    id: []const u8,
    index: *u32,
) error{WriteFailed}!void {
    std.debug.assert(id.len > 0);

    if (filter.operator == .equal) {
        try writer.print(" AND EXISTS (SELECT 1 FROM internal_record_fields f WHERE " ++
            "f.record = {s} AND ", .{id});
        try write_test(writer, filter, index);
        try writer.writeAll(")");

        return;
    }

    std.debug.assert(filter.values.len == 1);

    if (filter.operator == .contains) {
        try writer.print(" AND EXISTS (SELECT 1 FROM internal_records d, " ++
            "json_each(d.document) j WHERE d.id = {s} AND j.key = ?{d} AND j.type = 'text' " ++
            "AND instr(replace(lower(j.atom), '.', ''), lower(?{d})) > 0)", .{
            id, index.*, index.* + 1,
        });
        index.* += 2;

        return;
    }

    const kinds = if (filter.values[0] == .number) "'integer', 'real'" else "'text'";

    try writer.print(" AND EXISTS (SELECT 1 FROM internal_records d, json_each(d.document) j " ++
        "WHERE d.id = {s} AND j.key = ?{d} AND j.type IN ({s}) AND j.atom {s} ?{d})", .{
        id,
        index.*,
        kinds,
        operator_of(filter.operator),
        index.* + 1,
    });
    index.* += 2;
}

fn operator_of(operator: Operator) []const u8 {
    return switch (operator) {
        .equal => "=",
        .less => "<",
        .less_equal => "<=",
        .greater => ">",
        .greater_equal => ">=",
        .contains => unreachable,
    };
}

fn write_test(
    writer: *std.Io.Writer,
    filter: Filter,
    index: *u32,
) error{WriteFailed}!void {
    std.debug.assert(index.* >= bind_first);

    try write_scope(writer, "f");
    try writer.print(" AND f.field = ?{d} AND f.rank = {d}", .{
        index.*, @backingInt(filter.values[0].rank()),
    });
    index.* += 1;

    if (filter.operator == .contains) {
        try writer.print(" AND instr(replace(lower(f.value), '.', ''), lower(?{d})) > 0", .{
            index.*,
        });
        index.* += 1;
        return;
    }

    if (filter.values.len == 1) {
        try writer.print(" AND f.value {s} ?{d}", .{ operator_of(filter.operator), index.* });
        index.* += 1;
        return;
    }

    std.debug.assert(filter.operator == .equal);
    try writer.writeAll(" AND f.value IN (");

    for (0..filter.values.len) |each| {
        try writer.print("{s}?{d}", .{ if (each == 0) "" else ", ", index.* });
        index.* += 1;
    }

    try writer.writeAll(")");
}

fn bind(select: *db.Statement, scope: Scope, filters: []const Filter) records.Error!void {
    std.debug.assert(scope.plugin.len > 0);
    std.debug.assert(filters.len <= filters_max);

    try select.bind_text(1, scope.plugin);
    try select.bind_text(2, scope.app);
    try select.bind_text(3, scope.kind);

    var index: u31 = bind_first;

    for (filters) |filter| {
        try select.bind_text(index, filter.field);
        index += 1;

        for (filter.values) |value| {
            switch (value) {
                .number => |number| try select.bind_real(index, number),
                .text => |text| try select.bind_text(index, text),
                .boolean => |truth| try select.bind_int(index, @intFromBool(truth)),
            }

            index += 1;
        }
    }
}

/// How many of the scope's records every filter keeps: the first one's range of the index
/// gone through, the others asked of each record in it; no record read.
pub fn count(
    connection: *db.Db,
    arena: std.mem.Allocator,
    scope: Scope,
    filters: []const Filter,
) records.Error!u64 {
    std.debug.assert(filters.len > 0 and filters.len <= filters_max);

    var sql: std.Io.Writer.Allocating = .init(arena);

    write_count(&sql.writer, filters) catch return error.OutOfMemory;

    var select = try connection.prepare_dynamic(sql.written());
    defer select.finalize();

    try bind(&select, scope, filters);

    return if (try select.step()) @intCast(select.read_int()) else 0;
}

fn write_count(writer: *std.Io.Writer, filters: []const Filter) error{WriteFailed}!void {
    std.debug.assert(filters.len > 0);

    var index: u32 = bind_first;

    try writer.writeAll("SELECT COUNT(*) FROM (SELECT f.record FROM " ++
        "internal_record_fields f WHERE ");
    try write_test(writer, filters[0], &index);
    try writer.writeAll(") o WHERE 1");

    for (filters[1..]) |filter| {
        try write_asked(writer, filter, "o.record", &index);
    }
}
