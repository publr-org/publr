//! What a query's hints and order keys ask of the store: the fields it can filter and order
//! by exactly as the query would (`records.query_kind`), so it reads the records a query
//! wants, never the type's every one.

const std = @import("std");
const sdk = @import("../../../sdk.zig");
const store = @import("../../../store.zig");
const records = @import("../../record.zig");
const groq = @import("../../../lib/groq.zig");
const hinted = @import("hints.zig");

const Ctx = sdk.Ctx;
const Filter = store.documents.Filter;
const Query = store.documents.Query;
const Sort = store.documents.Sort;

/// Whole numbers a query's number holds exactly, up to this one.
const exact_max: f64 = 1 << 53;

/// The store's order for a query's keys: without any, by id, the order records were made in.
/// Null when the store orders one of them otherwise than the query.
pub fn sort_of(
    ctx: *Ctx,
    arena: std.mem.Allocator,
    handle: []const u8,
    keys: []const groq.OrderKey,
) groq.DatasetError!?Sort {
    std.debug.assert(handle.len > 0);

    if (keys.len == 0) {
        return .{
            .field = "",
            .column = .id,
        };
    }

    if (keys.len > store.documents.then_max + 1) {
        return null;
    }

    const ordered = try arena.alloc(Sort.Then, keys.len);

    for (keys, ordered) |key, *each| {
        const column = column_of(key.attribute);

        if (column == null and try kind_of(ctx, handle, key.attribute) == null) {
            return null;
        }

        // A record without the field holds null, after every value, and so first when the
        // order is reversed.
        each.* = .{
            .field = if (column == null) key.attribute else "",
            .column = column orelse .field,
            .descending = key.descending,
            .missing_first = key.descending,
        };
    }

    return .{
        .field = ordered[0].field,
        .column = ordered[0].column,
        .descending = ordered[0].descending,
        .missing_first = ordered[0].missing_first,
        .then = ordered[1..],
    };
}

/// `query` kept to what the hints allow, as far as the store can say it. True when it says
/// all they do, so every record it finds is one the hints keep; what it leaves out, or says
/// more loosely, is the filter's to ask of each record.
pub fn filter(
    ctx: *Ctx,
    arena: std.mem.Allocator,
    handle: []const u8,
    hints: []const groq.Hint,
    query: *Query,
) groq.DatasetError!bool {
    std.debug.assert(handle.len > 0);

    var exact = true;
    var filters: std.ArrayList(Filter) = .empty;

    try filters.appendSlice(arena, query.filters);

    for (hints) |hint| {
        const known = std.mem.eql(u8, hint.attribute, "_type") or
            std.mem.eql(u8, hint.attribute, "_id");

        if (known and hint.operator == .one_of) {
            continue;
        }

        if (hint.operator == .holds) {
            const room = filters.items.len < store.documents.filters_max;
            const said = if (room) try held_term(ctx, handle, hint) else null;

            if (said) |held| {
                try filters.append(arena, held.filter);
            }

            exact = exact and said != null and said.?.exact;
            continue;
        }

        if (column_of(hint.attribute)) |column| {
            exact = false;
            bound(query, column, hint);
            continue;
        }

        const reference = hint.operator == .one_of and
            try points(ctx, handle, hint.attribute);
        const kind = try kind_of(ctx, handle, hint.attribute) orelse if (reference)
            "reference"
        else {
            exact = false;
            continue;
        };

        if (filters.items.len == store.documents.filters_max) {
            exact = false;
            continue;
        }

        if (hint.operator == .match) {
            exact = false;

            for (try hinted.words_of(arena, hint.values[0].string)) |word| {
                if (filters.items.len < store.documents.filters_max and texts(kind)) {
                    try filters.append(arena, .{
                        .field = hint.attribute,
                        .operator = .holds,
                        .text = word,
                    });
                }
            }

            continue;
        }

        const said = try filter_of(arena, kind, hint) orelse {
            exact = false;
            continue;
        };

        // What a reference points at may read as something else: out of the reader's reach.
        exact = exact and !reference and !std.mem.eql(u8, kind, "datetime");
        try filters.append(arena, said);
    }

    query.filters = filters.items;

    return exact;
}

const Held = struct {
    filter: Filter,
    /// The field holds a list, so the record's own terms are what the query reads.
    exact: bool,
};

/// `$id in category` on a terms field: the records filed under the term themselves, found in
/// the index of terms, never by reading every record. Null for any other field.
fn held_term(ctx: *Ctx, handle: []const u8, hint: groq.Hint) groq.DatasetError!?Held {
    std.debug.assert(hint.operator == .holds);
    std.debug.assert(hint.values.len == 1);

    if (hint.values[0] != .string) {
        return null;
    }

    const filed = records.files_terms(ctx, handle, hint.attribute) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.DatasetFailed;
    } orelse return null;

    return .{
        .filter = .{
            .field = hint.attribute,
            .ref = hint.values[0].string,
            .membership = true,
            .chosen_only = true,
        },
        // A field holding one term holds no list: `in` keeps none, the filter says so.
        .exact = filed == .many,
    };
}

/// One hint on a field of `kind` as the store's filter; null when it compares otherwise.
fn filter_of(
    arena: std.mem.Allocator,
    kind: []const u8,
    hint: groq.Hint,
) error{OutOfMemory}!?Filter {
    std.debug.assert(kind.len > 0);

    var said: Filter = .{
        .field = hint.attribute,
        .operator = switch (hint.operator) {
            .one_of => .is,
            .less => .less,
            .less_equal => .at_most,
            .greater => .more,
            .greater_equal => .at_least,
            .match, .either, .holds => return null,
        },
    };

    if (hint.values.len != 1) {
        return texts_of(arena, kind, hint);
    }

    const value = hint.values[0];

    if (std.mem.eql(u8, kind, "datetime")) {
        const at = if (value == .string) moment(value.string) else null;

        // Compared as text by the query, as a moment here: the same to the second.
        said.int = switch (said.operator) {
            .less, .at_most => (at orelse return null) + 1000,
            .more, .at_least => (at orelse return null) - 1000,
            else => return null,
        };

        return said;
    }

    if (std.mem.eql(u8, kind, "integer") or std.mem.eql(u8, kind, "number")) {
        if (value != .number or @abs(value.number) >= exact_max) {
            return null;
        }

        said.real = value.number;
    } else if (std.mem.eql(u8, kind, "boolean")) {
        if (value != .boolean or hint.operator != .one_of) {
            return null;
        }

        said.int = @intFromBool(value.boolean);
    } else {
        if (value != .string) {
            return null;
        }

        said.text = value.string;
    }

    return said;
}

/// `field in ["a", "b"]`, of a field holding text.
fn texts_of(
    arena: std.mem.Allocator,
    kind: []const u8,
    hint: groq.Hint,
) error{OutOfMemory}!?Filter {
    std.debug.assert(hint.operator == .one_of);

    if (!texts(kind)) {
        return null;
    }

    const wanted = try arena.alloc([]const u8, hint.values.len);

    for (hint.values, wanted) |value, *text| {
        if (value != .string) {
            return null;
        }

        text.* = value.string;
    }

    return .{
        .field = hint.attribute,
        .operator = .any_of,
        .values = wanted,
    };
}

/// Whether a kind a query may ask the store for (`records.query_kind`) is kept as text.
fn texts(kind: []const u8) bool {
    std.debug.assert(kind.len > 0);

    for ([_][]const u8{ "datetime", "integer", "number", "boolean" }) |other| {
        if (std.mem.eql(u8, kind, other)) {
            return false;
        }
    }

    return true;
}

/// `_createdAt > "…"` as a bound on the column, loose by a second: the query compares text.
fn bound(query: *Query, column: Sort.Column, hint: groq.Hint) void {
    std.debug.assert(column != .field);

    if (column == .id or hint.values.len != 1 or hint.values[0] != .string) {
        return;
    }

    const at = moment(hint.values[0].string) orelse return;
    const after, const before = switch (column) {
        .created => .{ &query.created_after_ms, &query.created_before_ms },
        .updated => .{ &query.updated_after_ms, &query.updated_before_ms },
        else => unreachable,
    };

    if (hint.operator != .less and hint.operator != .less_equal) {
        after.* = @max(after.* orelse at - 1000, at - 1000);
    }

    if (hint.operator != .greater and hint.operator != .greater_equal) {
        before.* = @min(before.* orelse at + 1001, at + 1001);
    }
}

/// A moment written as documents write theirs (`2026-12-12T10:00:00Z`) or a day, in
/// milliseconds; null for any other text, which a query compares letter by letter.
fn moment(text: []const u8) ?i64 {
    const day = text.len == 10;
    var buffer: [20]u8 = undefined;
    const whole = if (day)
        std.fmt.bufPrint(&buffer, "{s}T00:00:00Z", .{text}) catch unreachable
    else
        text;

    if (whole.len < 20 or whole[10] != 'T' or whole[whole.len - 1] != 'Z') {
        return null;
    }

    const parsed = groq.datetimes.parse(whole) orelse return null;

    std.debug.assert(parsed.nanoseconds < 1_000_000_000);

    return parsed.seconds * 1000 + parsed.nanoseconds / 1_000_000;
}

fn kind_of(ctx: *Ctx, handle: []const u8, name: []const u8) groq.DatasetError!?[]const u8 {
    std.debug.assert(handle.len > 0);

    return records.query_kind(ctx, handle, name) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.DatasetFailed;
    };
}

fn points(ctx: *Ctx, handle: []const u8, name: []const u8) groq.DatasetError!bool {
    std.debug.assert(handle.len > 0);

    return records.finds_by_reference(ctx, handle, name) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.DatasetFailed;
    };
}

/// The record column a query's `_id`, `_createdAt` or `_updatedAt` reads; null for a field.
pub fn column_of(attribute: []const u8) ?Sort.Column {
    std.debug.assert(attribute.len <= 64 << 10);

    if (std.mem.eql(u8, attribute, "_id")) {
        return .id;
    }

    if (std.mem.eql(u8, attribute, "_createdAt")) {
        return .created;
    }

    return if (std.mem.eql(u8, attribute, "_updatedAt")) .updated else null;
}

test "a moment is read as documents write it, or as a day; other text is not one" {
    try std.testing.expectEqual(0, moment("1970-01-01"));
    try std.testing.expectEqual(1_500, moment("1970-01-01T00:00:01.500Z"));
    try std.testing.expectEqual(null, moment("1970-01-01T02:00:00+02:00"));
    try std.testing.expectEqual(null, moment("soon"));
}
