//! A query's window over an internal collection, read from its values in order
//! (`store/internal_fields.zig`): which records the query wants is found there, and only
//! those are read, through `plugin_data.find` as the caller may read them.

const std = @import("std");
const sdk = @import("../../../sdk.zig");
const registry = @import("../../../server/registry.zig");
const model = @import("../../../model.zig");
const store = @import("../../../store.zig");
const internal = @import("../../internal.zig");
const groq = @import("../../../lib/groq.zig");
const hinted = @import("hints.zig");

const Ctx = sdk.Ctx;
const Value = groq.Value;
const fields = store.internal_fields;

/// A collection as a query names it.
pub const Named = struct {
    owner: []const u8,
    collection: model.internal_record.Collection,
};

/// What the store is asked for, and whether it says all the hints do.
pub const Said = struct {
    asked: fields.Asked,
    exact: bool,
};

/// The store's question for the hints and the keys; null when the store orders by one of
/// them otherwise than the query, or may not be asked: a collection with fields only some
/// may read, an order by a computed field.
pub fn said_of(
    ctx: *Ctx,
    arena: std.mem.Allocator,
    named: Named,
    hints: []const groq.Hint,
    keys: []const groq.OrderKey,
) groq.DatasetError!?Said {
    std.debug.assert(named.owner.len > 0);

    const visibility = @import("../../document/visibility.zig");

    if (keys.len > fields.then_max + 1 or visibility.any_hidden(named.collection.rules)) {
        return null;
    }

    var order: fields.Order = .{};

    if (keys.len > 0) {
        const all = try arena.alloc(fields.Order, keys.len);

        for (keys, all) |key, *each| {
            each.* = order_of(named.collection, key) orelse return null;
        }

        order = all[0];
        order.then = all[1..];
    }

    const target = internal.scope_of(
        ctx,
        named.owner,
        null,
        named.collection.kind,
        false,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Dropped error: what may not be read is refused by the read of every candidate.
        else => return null,
    };
    var exact = true;
    var filters: std.ArrayList(fields.Filter) = .empty;

    for (hints) |hint| {
        if (std.mem.eql(u8, hint.attribute, "_type") and hint.operator == .one_of) {
            continue;
        }

        if (hint.operator == .match) {
            exact = false;

            const name = hint.attribute;
            // A long text is in no index: only the filter can say whether it matches.
            const kept = stored(named.collection, name) and
                !(fields.has_long(ctx.db, target.scope, name) catch |err| return failed(err));

            for (try hinted.words_of(arena, hint.values[0].string)) |word| {
                const room = filters.items.len < fields.filters_max;

                if (kept and room and word.len <= fields.text_max) {
                    const one = try arena.alloc(fields.Value, 1);

                    one[0] = .{
                        .text = word,
                    };
                    try filters.append(arena, .{
                        .field = name,
                        .operator = .contains,
                        .values = one,
                    });
                }
            }

            continue;
        }

        const filter = if (filters.items.len < fields.filters_max)
            try filter_of(arena, named.collection, hint)
        else
            null;

        if (filter) |known| {
            try filters.append(arena, known);
        } else {
            exact = false;
        }
    }

    return .{
        .asked = .{
            .scope = target.scope,
            .filters = filters.items,
            .order = order,
        },
        .exact = exact,
    };
}

fn order_of(collection: model.internal_record.Collection, key: groq.OrderKey) ?fields.Order {
    std.debug.assert(collection.kind.len > 0);

    if (std.mem.eql(u8, key.attribute, "_id")) {
        return .{
            .descending = key.descending,
        };
    }

    if (std.mem.eql(u8, key.attribute, "_createdAt")) {
        return .{
            .by = .created,
            .descending = key.descending,
        };
    }

    if (!stored(collection, key.attribute)) {
        return null;
    }

    return .{
        .by = .field,
        .field = key.attribute,
        .descending = key.descending,
    };
}

/// Whether a field's stored value is the one a query reads: its own, not a `_` attribute,
/// nor one worked out again as it is read.
fn stored(collection: model.internal_record.Collection, name: []const u8) bool {
    std.debug.assert(collection.kind.len > 0);

    return name.len > 0 and name[0] != '_' and
        !model.internal_record.computes(collection, name);
}

fn filter_of(
    arena: std.mem.Allocator,
    collection: model.internal_record.Collection,
    hint: groq.Hint,
) error{OutOfMemory}!?fields.Filter {
    const counted = hint.values.len > 0 and hint.values.len <= fields.values_max;

    const compares = hint.operator != .either and hint.operator != .match and
        hint.operator != .holds;

    if (!compares or !counted or !stored(collection, hint.attribute)) {
        return null;
    }

    const values = try arena.alloc(fields.Value, hint.values.len);

    for (hint.values, values) |given, *value| {
        value.* = switch (given) {
            .number => |number| .{
                .number = number,
            },
            .string => |text| if (text.len <= fields.text_max) .{
                .text = text,
            } else return null,
            .boolean => |truth| .{
                .boolean = truth,
            },
            else => return null,
        };

        if (std.meta.activeTag(value.*) != std.meta.activeTag(values[0])) {
            return null;
        }
    }

    // A longer text may lie on either side of the bound: only what is kept is compared.
    if (hint.operator != .one_of and values[0] == .text) {
        return null;
    }

    return .{
        .field = hint.attribute,
        .operator = switch (hint.operator) {
            .one_of => .equal,
            .less => .less,
            .less_equal => .less_equal,
            .greater => .greater,
            .greater_equal => .greater_equal,
            .match, .either, .holds => unreachable,
        },
        .values = values,
    };
}

/// Whether the caller may read the collection at all, asked as `plugin_data.find` asks it.
pub fn admitted(ctx: *Ctx, named: Named) groq.DatasetError!bool {
    std.debug.assert(named.owner.len > 0);

    _ = registry.SDK.admitted(ctx, internal.Find, .{
        .plugin = named.owner,
        .kind = named.collection.kind,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotFound, error.Denied, error.Invalid => return false,
        else => return error.DatasetFailed,
    };

    return true;
}

/// A page built from a window depends on the whole collection: a record made tomorrow may
/// be on it.
pub fn depends(ctx: *Ctx, named: Named) groq.DatasetError!void {
    std.debug.assert(named.owner.len > 0);

    const kind = named.collection.kind;
    const target = internal.scope_of(ctx, named.owner, null, kind, false) catch |err| {
        return failed(err);
    };

    internal.drawn_matched(ctx, target, null) catch |err| return failed(err);
}

/// The first `end` ids of what `said` asks; null when the store cannot put them in order.
pub fn first(
    ctx: *Ctx,
    arena: std.mem.Allocator,
    said: *const Said,
    end: u64,
) groq.DatasetError!?[]const []const u8 {
    if (end > fields.end_max) {
        return error.TooMuchWork;
    }

    return fields.first(ctx.db, arena, said.asked, @intCast(end)) catch |err| failed(err);
}

/// How many records `said` keeps, when it says all the filter does.
pub fn count(ctx: *Ctx, arena: std.mem.Allocator, said: *const Said) groq.DatasetError!u64 {
    std.debug.assert(said.exact);

    const asked = said.asked;

    if (asked.filters.len == 0) {
        return store.internal_records.count(ctx.db, asked.scope, null) catch |err| failed(err);
    }

    return fields.count(ctx.db, arena, asked.scope, asked.filters) catch |err| failed(err);
}

fn failed(err: anyerror) groq.DatasetError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.DatasetFailed;
}
