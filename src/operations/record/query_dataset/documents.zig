//! A record as a query sees it, and the order queries read records in.

const std = @import("std");
const groq = @import("../../../lib/groq.zig");
const Json = @import("../../../publr/operation.zig").Json;

const Value = groq.Value;

pub fn by_id(_: void, left: Value, right: Value) bool {
    std.debug.assert(left == .object and right == .object);

    const left_id = left.object.get("_id").?.string;
    const right_id = right.object.get("_id").?.string;

    return std.mem.order(u8, left_id, right_id) == .lt;
}

/// Whether `left` comes before `right` by a query's order keys, by id where they are the
/// same: the order `order()` gives documents read in id order.
pub fn in_order(keys: []const groq.OrderKey, left: Value, right: Value) bool {
    std.debug.assert(left == .object and right == .object);

    for (keys) |key| {
        const compared = groq.values.total_compare(
            left.object.get(key.attribute) orelse .null,
            right.object.get(key.attribute) orelse .null,
        );

        if (compared != .equal) {
            return (compared == .greater) == key.descending;
        }
    }

    return by_id({}, left, right);
}

/// Sorted documents with each kept once: the same one stands next to itself.
pub fn each_once(documents: []Value) []Value {
    std.debug.assert(documents.len <= 1 << 24);

    var kept: usize = 0;

    for (documents) |document| {
        const id = document.object.get("_id").?.string;
        const same = kept > 0 and
            std.mem.eql(u8, documents[kept - 1].object.get("_id").?.string, id);

        if (!same) {
            documents[kept] = document;
            kept += 1;
        }
    }

    return documents[0..kept];
}

/// The columns a query sees as `_` attributes.
pub const Columns = struct {
    id: []const u8,
    type: []const u8,
    created_at: i64,
    updated_at: i64,
    /// The record's status as stored (`published`, `checkout.placed`); an internal record
    /// has none.
    status: ?[]const u8 = null,
    /// A term's place in its taxonomy's tree; a record has none.
    term: ?Placed = null,
};

/// Where a term sits: under `parent` (its id), or at the root when null.
pub const Placed = struct {
    parent: ?[]const u8,
};

/// A record as a query sees it from its document as it crossed (`document_of_value`).
pub fn document_of(
    arena: std.mem.Allocator,
    record: Columns,
    document: Json,
) groq.DatasetError!Value {
    std.debug.assert(record.id.len > 0);

    // Read straight into the query's values: the document crosses in one walk.
    const fields = @import("free_values.zig").read(arena, .{
        .bytes = document.bytes,
    }) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.DatasetFailed;
    };

    return document_of_value(arena, record, fields);
}

/// A record as a query sees it: its columns as `_` attributes, its `status`, then its fields
/// as stored (`fields`, an object).
pub fn document_of_value(
    arena: std.mem.Allocator,
    record: Columns,
    fields: Value,
) groq.DatasetError!Value {
    var builder: groq.values.ObjectBuilder = .{};
    var buffer: [40]u8 = undefined;

    try builder.put(arena, "_id", .{
        .string = record.id,
    });
    try builder.put(arena, "_type", .{
        .string = record.type,
    });
    try builder.put(arena, "_createdAt", .{
        .string = try arena.dupe(u8, groq.datetimes.format(&buffer, .{
            .seconds = @divFloor(record.created_at, 1000),
            .nanoseconds = @intCast(@mod(record.created_at, 1000) * 1_000_000),
        })),
    });
    try builder.put(arena, "_updatedAt", .{
        .string = try arena.dupe(u8, groq.datetimes.format(&buffer, .{
            .seconds = @divFloor(record.updated_at, 1000),
            .nanoseconds = @intCast(@mod(record.updated_at, 1000) * 1_000_000),
        })),
    });

    if (record.status) |status| {
        try builder.put(arena, "status", .{
            .string = status,
        });
    }

    // A reference to the term above, followed with `parent->`; null at the root.
    if (record.term) |placed| {
        const parent: Value = if (placed.parent) |id| .{
            .string = id,
        } else .null;

        try builder.put(arena, "parent", parent);
    }

    if (fields == .object) {
        for (fields.object.keys, fields.object.values) |key, held| {
            try builder.put(arena, key, held);
        }
    }

    return .{
        .object = builder.object(),
    };
}

/// A document read as JSON values, as query values made in `arena` with every string
/// copied in: what `groq.values.from_json` and then `groq.values.copy` make, in one pass.
pub fn value_copied(arena: std.mem.Allocator, json: std.json.Value) error{OutOfMemory}!Value {
    std.debug.assert(json != .number_string or json.number_string.len > 0);

    return switch (json) {
        .null, .bool, .integer, .float, .number_string => groq.values.from_json(arena, json),
        .string => |text| .{
            .string = try arena.dupe(u8, text),
        },
        .array => |array| {
            const items = try arena.alloc(Value, array.items.len);

            for (array.items, items) |item, *value| {
                value.* = try value_copied(arena, item);
            }

            return .{
                .array = items,
            };
        },
        .object => |object| {
            const keys = try arena.alloc([]const u8, object.count());
            const held = try arena.alloc(Value, object.count());

            for (object.keys(), object.values(), keys, held) |key, item, *kept, *value| {
                kept.* = try arena.dupe(u8, key);
                value.* = try value_copied(arena, item);
            }

            return .{
                .object = .{
                    .keys = keys,
                    .values = held,
                },
            };
        },
    };
}
