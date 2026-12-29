//! A list's conditions on records' own fields: each filter one operator over the values
//! index (`v`), or over the term memberships (`m`) for a terms field, ancestors included.
//! Every value is bound; the text written holds only literals and placeholder numbers.

const std = @import("std");
const db = @import("../../lib/db.zig");

pub const filters_max: u32 = 8;

pub const Operator = enum {
    is,
    is_not,
    contains,
    not_contains,
    starts_with,
    /// Contains, dots left out of the text: what a query's `match` needs of it.
    holds,
    less,
    more,
    at_most,
    at_least,
    /// `low <= value <= high`.
    between,
    /// `low <= value < high`: a day, a span of time.
    within,
    /// Not within.
    outside,
    any_of,
    none_of,
    all_of,
};

/// One field's condition. The value is the one of `text`, `int`, `real` or `ref` the field's
/// kind stores; `any_of`, `none_of` and `all_of` take `values` (texts, bound as a list) or,
/// for a filter a person wrote, `values_json` (the JSON array they gave) instead.
pub const Filter = struct {
    field: []const u8,
    operator: Operator = .is,
    text: ?[]const u8 = null,
    int: ?i64 = null,
    real: ?f64 = null,
    ref: ?[]const u8 = null,
    /// The upper end for `between`, `within` and `outside`, of the value's kind.
    text_high: ?[]const u8 = null,
    int_high: ?i64 = null,
    real_high: ?f64 = null,
    /// A terms field: matched through the membership index, ancestors included.
    membership: bool = false,
    /// With `membership`: only the terms a record was filed under itself, as its document
    /// holds them, never the ones above them.
    chosen_only: bool = false,
    values_json: ?[]const u8 = null,
    values: ?[]const []const u8 = null,
};

pub const Error = error{OutOfMemory};

/// Whether a filter's operator and values fit together.
pub fn valid(filter: Filter) bool {
    std.debug.assert(filter.field.len > 0);

    if (filter.values_json != null and filter.values != null) {
        return false;
    }

    const listed = filter.values_json != null or filter.values != null;
    const ranged = filter.int_high != null or filter.real_high != null or
        filter.text_high != null;
    const textual = switch (filter.operator) {
        .contains, .not_contains, .starts_with, .holds => true,
        else => false,
    };

    if (filter.membership and !(filter.operator == .is or listing(filter.operator))) {
        return false;
    }

    if (filter.chosen_only and (!filter.membership or filter.operator == .all_of)) {
        return false;
    }

    if (textual and filter.text == null) {
        return false;
    }

    return listed == listing(filter.operator) and ranged == range(filter.operator);
}

/// How many placeholders a filter takes: its field, its value, and a range's upper end.
pub fn binds_of(filter: Filter) u32 {
    std.debug.assert(filter.field.len > 0);

    return if (range(filter.operator)) 3 else 2;
}

fn listing(operator: Operator) bool {
    return operator == .any_of or operator == .none_of or operator == .all_of;
}

fn range(operator: Operator) bool {
    return operator == .between or operator == .within or operator == .outside;
}

/// The operator a negative one excludes: `is_not` keeps what `is` does not.
fn positive_of(operator: Operator) Operator {
    const positive: Operator = switch (operator) {
        .is_not => .is,
        .not_contains => .contains,
        .outside => .within,
        .none_of => .any_of,
        else => operator,
    };

    std.debug.assert(positive != .is_not and positive != .not_contains);
    std.debug.assert(positive != .outside and positive != .none_of);

    return positive;
}

pub fn Writer(
    comptime documents: []const u8,
    comptime values: []const u8,
    comptime assignments: ?[]const u8,
) type {
    return struct {
        /// One filter on the copy in `slot`, as ` AND ...`; the field is `?{field}`, its
        /// value (and a range's upper end) the placeholders after it. A record without the
        /// value matches every negative operator.
        pub fn write(
            writer: *std.Io.Writer,
            filter: Filter,
            slot: []const u8,
            one_type: bool,
            field: u32,
        ) Error!void {
            std.debug.assert(valid(filter));
            std.debug.assert(field > 1);

            const negative = positive_of(filter.operator) != filter.operator;
            const not = if (negative) "NOT " else "";
            const column = if (filter.membership) "m.term" else "v.value";

            const list = list_function(filter);

            if (filter.operator == .all_of) {
                return write_all_of(writer, filter.membership, slot, field, list);
            }

            if (filter.membership) {
                const from = assignments orelse unreachable;

                try print(writer, " AND {s}EXISTS (SELECT 1 FROM {s} m WHERE m.record = r.id " ++
                    "AND m.field = ?{d} AND m.slot = {s} {s}AND ", .{
                    not,
                    from,
                    field,
                    slot,
                    chosen_of(filter),
                });
            } else if (one_type) {
                // Pending copies are few, and the values index holds live ones only: they are
                // found from the records with changes waiting, never by reading every row.
                if (std.mem.eql(u8, slot, "'pending'")) {
                    try print(writer, " AND r.id {s}IN (SELECT c.id FROM {s} c WHERE " ++
                        "c.type_id = ?1 AND c.changed = 1 AND EXISTS (SELECT 1 FROM {s} v " ++
                        "WHERE v.record = c.id AND v.slot = {s} AND v.field = ?{d} " ++
                        "AND v.kind <> 'long' AND ", .{ not, documents, values, slot, field });
                    try write_test(writer, positive_of(filter.operator), column, field + 1, list);
                    try print(writer, "))", .{});

                    return;
                }

                try print(writer, " AND r.id {s}IN (SELECT v.record FROM {s} v WHERE " ++
                    "v.type_id = ?1 AND v.field = ?{d} AND v.slot = {s} " ++
                    "AND v.kind <> 'long' AND ", .{ not, values, field, slot });
            } else {
                try print(writer, " AND {s}EXISTS (SELECT 1 FROM {s} v WHERE v.record = r.id " ++
                    "AND +v.type_id = r.type_id AND v.field = ?{d} AND v.slot = {s} " ++
                    "AND v.kind <> 'long' AND ", .{ not, values, field, slot });
            }

            try write_test(writer, positive_of(filter.operator), column, field + 1, list);
            try print(writer, ")", .{});
        }

        /// Whether an index finds a filter's records by what they hold: a value, one of a
        /// few, a range of them, or a term.
        pub fn indexed(filter: Filter) bool {
            std.debug.assert(valid(filter));

            return switch (filter.operator) {
                .is, .any_of, .less, .more, .at_most, .at_least, .between, .within => true,
                // Every value of the field is gone through, in its index: none of the records.
                .contains, .holds, .starts_with => true,
                else => false,
            };
        }

        /// The records one type's filter may keep, from the index of live values or of
        /// terms, and every one with pending changes, whose latest copy may hold another:
        /// as ` AND r.id IN (…)`, beside the filter itself. What a list starts from when few
        /// records match; the type is `?1`, the field `?{field}`.
        pub fn write_found(writer: *std.Io.Writer, filter: Filter, field: u32) Error!void {
            std.debug.assert(indexed(filter));
            std.debug.assert(field > 1);

            const list = list_function(filter);

            if (filter.membership) {
                const from = assignments orelse unreachable;

                try print(writer, " AND r.id IN (SELECT m.record FROM {s} m WHERE " ++
                    "m.slot = 'live' AND m.field = ?{d} {s}AND ", .{
                    from,
                    field,
                    chosen_of(filter),
                });
                try write_test(writer, filter.operator, "m.term", field + 1, list);
            } else {
                try print(writer, " AND r.id IN (SELECT v.record FROM {s} v WHERE " ++
                    "v.type_id = ?1 AND v.field = ?{d} AND v.slot = 'live' " ++
                    "AND v.kind <> 'long' AND ", .{ values, field });
                try write_test(writer, filter.operator, "v.value", field + 1, list);
            }

            try print(writer, " UNION ALL SELECT c.id FROM {s} c WHERE c.type_id = ?1 " ++
                "AND c.changed = 1)", .{documents});
        }

        /// Every one of the listed values held: as many distinct matches as values listed.
        fn write_all_of(
            writer: *std.Io.Writer,
            membership: bool,
            slot: []const u8,
            field: u32,
            list: []const u8,
        ) Error!void {
            std.debug.assert(field > 1);
            std.debug.assert(slot.len > 0);

            const listed = field + 1;

            if (membership) {
                const from = assignments orelse unreachable;

                return print(writer, " AND (SELECT COUNT(DISTINCT m.term) FROM {s} m " ++
                    "WHERE m.record = r.id AND m.field = ?{d} AND m.slot = {s} AND m.term IN " ++
                    "(SELECT value FROM {s}(?{d}))) = (SELECT count(*) FROM {s}(?{d}))", .{
                    from, field, slot, list, listed, list, listed,
                });
            }

            try print(writer, " AND (SELECT COUNT(DISTINCT v.value) FROM {s} v " ++
                "WHERE v.record = r.id AND v.field = ?{d} AND v.slot = {s} " ++
                "AND v.kind <> 'long' AND v.value IN (SELECT value FROM {s}(?{d}))) = " ++
                "(SELECT count(*) FROM {s}(?{d}))", .{
                values,
                field,
                slot,
                list,
                listed,
                list,
                listed,
            });
        }
    };
}

/// What keeps a membership to the terms a record was filed under itself, when asked.
fn chosen_of(filter: Filter) []const u8 {
    std.debug.assert(filter.membership or !filter.chosen_only);
    std.debug.assert(filter.field.len > 0);

    return if (filter.chosen_only) "AND m.explicit = 1 " else "";
}

/// The test on one row's `column`, its value at `?{value}` (and a range's end after it).
fn write_test(
    writer: *std.Io.Writer,
    operator: Operator,
    column: []const u8,
    value: u32,
    list: []const u8,
) Error!void {
    std.debug.assert(value > 2);
    std.debug.assert(positive_of(operator) == operator);

    const args = .{ column, value };

    switch (operator) {
        .is => try print(writer, "{s} = ?{d}", args),
        .contains => try print(writer, "instr(lower({s}), lower(?{d})) > 0", args),
        .holds => try print(
            writer,
            "instr(replace(lower({s}), '.', ''), lower(?{d})) > 0",
            args,
        ),
        .starts_with => try print(writer, "lower(substr({s}, 1, length(?{d}))) = lower(?{d})", .{
            column, value, value,
        }),
        .less => try print(writer, "{s} < ?{d}", args),
        .more => try print(writer, "{s} > ?{d}", args),
        .at_most => try print(writer, "{s} <= ?{d}", args),
        .at_least => try print(writer, "{s} >= ?{d}", args),
        .between => try print(writer, "{s} >= ?{d} AND {s} <= ?{d}", .{
            column, value, column, value + 1,
        }),
        .within => try print(writer, "{s} >= ?{d} AND {s} < ?{d}", .{
            column, value, column, value + 1,
        }),
        .any_of => try print(writer, "{s} IN (SELECT value FROM {s}(?{d}))", .{
            column,
            list,
            value,
        }),
        .is_not, .not_contains, .outside, .none_of, .all_of => unreachable,
    }
}

/// The table function a filter's list is read through: `carray` for texts bound as a list,
/// `json_each` for the JSON array a person wrote.
fn list_function(filter: Filter) []const u8 {
    std.debug.assert(valid(filter));

    return if (filter.values != null) "carray" else "json_each";
}

fn print(writer: *std.Io.Writer, comptime format: []const u8, args: anytype) Error!void {
    writer.print(format, args) catch return error.OutOfMemory;
}

/// Binds a filter's field and values from `bind_index` on; answers the next number.
pub fn bind(select: *db.Statement, filter: Filter, bind_index: u31) db.Error!u31 {
    std.debug.assert(valid(filter));
    std.debug.assert(bind_index > 1);

    const value = bind_index + 1;

    try select.bind_text(bind_index, filter.field);

    if (filter.values) |given| {
        try select.bind_texts(value, given);
    } else if (filter.values_json) |given| {
        try select.bind_text(value, given);
    } else if (filter.text) |text| {
        try select.bind_text(value, text);
    } else if (filter.real) |real| {
        try select.bind_real(value, real);
    } else if (filter.ref) |ref| {
        try select.bind_text(value, ref);
    } else {
        try select.bind_int(value, filter.int orelse 0);
    }

    if (filter.text_high) |high| {
        try select.bind_text(value + 1, high);
    } else if (filter.real_high) |high| {
        try select.bind_real(value + 1, high);
    } else if (filter.int_high) |high| {
        try select.bind_int(value + 1, high);
    }

    return bind_index + @as(u31, @intCast(binds_of(filter)));
}

test "operators and values fit, or the filter is refused" {
    try std.testing.expect(valid(.{
        .field = "views",
        .operator = .between,
        .int = 1,
        .int_high = 9,
    }));
    try std.testing.expect(!valid(.{
        .field = "views",
        .operator = .between,
        .int = 1,
    }));
    try std.testing.expect(!valid(.{
        .field = "tags",
        .operator = .contains,
        .membership = true,
        .text = "a",
    }));
    try std.testing.expect(!valid(.{
        .field = "tags",
        .operator = .any_of,
    }));
    try std.testing.expectEqual(@as(u32, 3), binds_of(.{
        .field = "at",
        .operator = .within,
        .int = 0,
        .int_high = 1,
    }));
}
