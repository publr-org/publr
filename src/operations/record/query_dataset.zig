//! The records a query reads, as the caller may read them: `*[...]` through `record.list`
//! (types in reach, statuses by perspective, own records when the grant says so), narrowed
//! by the filter's hints (`_type`, `_id`, one field's value); `->` by id, an unreadable
//! record named as such. Each record is a document: `_id`, `_type`, `_createdAt`,
//! `_updatedAt` and its fields, without the ones the grant hides. A taxonomy's terms are
//! documents of `_type == "<taxonomy>"`, read through `term.list` as the caller may read
//! them, each with its `parent`, and followed by id as records are. Accounts are documents
//! of `_type == "user"` (`query_dataset/users.zig`).

const std = @import("std");
const sdk = @import("../../sdk.zig");
const registry = @import("../../server/registry.zig");
const model = @import("../../model.zig");
const store = @import("../../store.zig");
const records = @import("../record.zig");
const internal = @import("../internal.zig");
const terms = @import("../term.zig");
const sealing = @import("../document/sealing.zig");
const hinted = @import("query_dataset/hints.zig");
const documents_module = @import("query_dataset/documents.zig");
const users = @import("query_dataset/users.zig");
const said = @import("query_dataset/narrow.zig");
const internal_window = @import("query_dataset/internal_window.zig");

const groq = @import("../../lib/groq.zig");
const Value = groq.Value;
const Ctx = sdk.Ctx;
const Grant = sdk.Grant;

/// Records a query may read in all: past this it is refused, asking for less.
pub const documents_max: u32 = 50_000;
/// Records read at once, in the request's scratch: a page with its working copies stays
/// well inside it, and only what the filter keeps is copied out.
const page_size: u32 = 20;
/// Records read at once when each holds only the fields a query names and none of their
/// virtual fields is worked out: small documents, as many as a list gives.
const page_size_narrow: u32 = records.list_max;
/// The first page of whole documents or worked-out virtual fields, whose weight a record is
/// unknown until one is read: small, so it never runs past the scratch; the pages after it
/// grow to what it took.
const page_size_first: u32 = 5;

pub const Type = struct {
    handle: []const u8,
    /// Its records read live only, whatever the rest of the query reads.
    live_only: bool = false,
    /// The running plugin's own type: read in every status whoever it runs for, as its other
    /// record operations do; the plugin's operation decides whether a record is the caller's.
    own: bool = false,
};

/// An internal record collection the running plugin reads, by its full name.
pub const Internal = struct {
    /// `<plugin>.<kind>`, what `_type` names it by.
    handle: []const u8,
    owner: []const u8,
    collection: model.internal_record.Collection,
};

pub const Source = struct {
    ctx: *Ctx,
    granted: *const Grant,
    /// Readable types, by handle.
    types: []const Type,
    /// Readable taxonomies, by handle: their terms are documents of that `_type`.
    taxonomies: []const Type = &.{},
    /// Readable internal record collections.
    internal: []const Internal = &.{},
    /// Types the caller may not read: a query naming one is refused.
    out_of_reach: []const []const u8,
    /// The type a refused query named.
    refused_type: []const u8 = "",
    /// The statuses read: each live one (perspective `published`), or, when null, what a list
    /// shows by default (every listed status the grant allows).
    live: ?[]const []const u8,
    /// The live statuses a type read live only (`Type.live_only`) keeps to.
    live_statuses: []const []const u8 = &.{},
    /// Only this user's records, when the query's grant reaches no others.
    owner: ?[]const u8 = null,
    /// Records in the trash too; every other read leaves them out.
    trashed: bool = false,
    /// What the caller may read of accounts, documents of `_type == "user"`.
    users: users.Reach = .none,
    read: u32 = 0,
    /// Whether the query reads any virtual field (`query_dataset/reads.zig`), and which:
    /// empty names every one.
    expand: bool = true,
    expand_fields: []const []const u8 = &.{},
    /// The fields each document holds, when the query reads only those (`query_dataset/
    /// reads.zig`); null for every one.
    fields: ?[]const []const u8 = null,
    /// What each `->` found, by id: a record followed from many rows is read once a query.
    followed: std.StringHashMapUnmanaged(groq.Found) = .empty,

    const vtable: groq.Dataset.VTable = .{
        .everything = &everything,
        .candidates = &candidates,
        .find = &find,
        .count = &count_of,
        .window = &window_of,
        .ordered = &may_order,
    };

    pub fn dataset(source: *Source) groq.Dataset {
        return .{
            .context = source,
            .vtable = &vtable,
        };
    }

    fn of(context: *anyopaque) *Source {
        return @ptrCast(@alignCast(context));
    }

    /// Refuses an order by a sealed field, of the sorted records or of those a reference in
    /// them points at: what is sealed is never put in order, as no list does either.
    fn may_order(
        context: *anyopaque,
        arena: std.mem.Allocator,
        hints: []const groq.Hint,
        by: []const groq.OrderedBy,
    ) groq.DatasetError!void {
        std.debug.assert(by.len > 0);

        const source = of(context);
        const wanted = hinted.hint_values(hints, "_type");

        for (source.types) |each| {
            const sorted = wanted == null or hinted.holds_string(wanted.?, each.handle);

            for (by) |name| {
                switch (name.via) {
                    .none => if (sorted) {
                        try source.refuse_sealed(arena, each.handle, name.attribute);
                    },
                    .unknown => try source.refuse_sealed(arena, each.handle, name.attribute),
                    .field => |field| if (sorted) {
                        try source.refuse_behind(arena, each.handle, field, name.attribute);
                    },
                }
            }
        }
    }

    /// `refuse_sealed` for every type the reference `field` may point at.
    fn refuse_behind(
        source: *Source,
        arena: std.mem.Allocator,
        handle: []const u8,
        field: []const u8,
        name: []const u8,
    ) groq.DatasetError!void {
        std.debug.assert(handle.len > 0);

        const def = try source.definition_of(handle) orelse return;

        for (def.fields) |each| {
            if (!std.mem.eql(u8, each.name, field)) {
                continue;
            }

            if (each.options.to.len == 0) {
                for (source.types) |target| {
                    try source.refuse_sealed(arena, target.handle, name);
                }
            }

            for (each.options.to) |target| {
                try source.refuse_sealed(arena, target, name);
            }
        }
    }

    fn refuse_sealed(
        source: *Source,
        arena: std.mem.Allocator,
        handle: []const u8,
        name: []const u8,
    ) groq.DatasetError!void {
        std.debug.assert(handle.len > 0);

        // The query's own names (`_id`, `_createdAt`) are no field's.
        if (name.len == 0 or name[0] == '_') {
            return;
        }

        const ctx = source.ctx;
        const def = try source.definition_of(handle) orelse return;

        for (def.fields) |field| {
            if (!std.mem.eql(u8, field.name, name) or !sealing.seals(ctx, def, field)) {
                continue;
            }

            // The failure is kept in `ctx`: the query is refused with its words.
            ctx.failure = .{
                .name = "SealedField",
                .status = 422,
                .message = try std.fmt.allocPrint(arena, "`{s}` of `{s}` is encrypted, and " ++
                    "encrypted fields are never sorted by: order by another field, or by " ++
                    "`_createdAt`", .{ name, handle }),
            };

            return error.DatasetFailed;
        }
    }

    fn definition_of(
        source: *Source,
        handle: []const u8,
    ) groq.DatasetError!?model.content_type.Def {
        std.debug.assert(handle.len > 0);

        const found = records.domain.definition.find(source.ctx, handle) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.DatasetFailed;
        };

        return if (found) |row| row.def else null;
    }

    fn everything(context: *anyopaque, arena: std.mem.Allocator) groq.DatasetError![]const Value {
        return candidates(context, arena, &.{}, null);
    }

    /// The readable records the hints allow that `keep` keeps: of the hinted types (or
    /// every readable one), the hinted ids, the first hinted field's value.
    fn candidates(
        context: *anyopaque,
        arena: std.mem.Allocator,
        hints: []const groq.Hint,
        keep: ?groq.Keep,
    ) groq.DatasetError![]const Value {
        const source = of(context);

        if (hinted.either(hints)) |sides| {
            const rest = try hinted.without_either(arena, hints);

            return source.united(arena, sides, rest, keep);
        }

        var documents: std.ArrayList(Value) = .empty;
        const wanted_types = hinted.hint_values(hints, "_type");

        std.debug.assert(source.types.len <= 4096);

        if (wanted_types) |types| {
            for (source.out_of_reach) |handle| {
                if (hinted.holds_string(types, handle)) {
                    source.refused_type = handle;
                    return error.OutOfReach;
                }
            }

            if (source.users == .none and hinted.holds_string(types, users.handle)) {
                source.refused_type = users.handle;
                return error.OutOfReach;
            }
        }

        const ids = try hinted.id_list(arena, hints);
        const field = hinted.field_hint(hints);
        const wants_users = if (wanted_types) |types|
            hinted.holds_string(types, users.handle)
        else
            true;

        if (source.users != .none and wants_users) {
            try users.read(source.ctx, arena, source.users, ids, documents_max, &documents);
        }

        for (source.types) |each| {
            if (wanted_types) |types| {
                if (!hinted.holds_string(types, each.handle)) {
                    continue;
                }
            }

            try source.read_type(arena, .{
                .type = each,
                .ids = ids,
                .field = field,
                .ranges = try hinted.ranges(arena, hints),
                .keep = keep,
            }, &documents);
        }

        for (source.taxonomies) |each| {
            if (wanted_types) |types| {
                if (!hinted.holds_string(types, each.handle)) {
                    continue;
                }
            }

            try source.read_type(arena, .{
                .type = each,
                .terms = true,
                .ids = ids,
                .field = term_hint(field),
                .keep = keep,
            }, &documents);
        }

        for (source.internal) |each| {
            if (wanted_types) |types| {
                if (!hinted.holds_string(types, each.handle)) {
                    continue;
                }
            }

            if (ids == null and try source.found_internal(arena, each, hints, keep, &documents)) {
                continue;
            }

            try source.read_internal(arena, each, .{
                .ids = ids,
                .field = field,
                .keep = keep,
            }, &documents);
        }

        // Ids are time-ordered: by id is the order records were made in, across types.
        std.mem.sort(Value, documents.items, {}, documents_module.by_id);

        return documents.items;
    }

    /// The kept records of a filter with an `||`: each side's read by what it says, one
    /// found by several held once.
    fn united(
        source: *Source,
        arena: std.mem.Allocator,
        sides: []const []const groq.Hint,
        rest: []const groq.Hint,
        keep: ?groq.Keep,
    ) groq.DatasetError![]const Value {
        std.debug.assert(sides.len > 0);

        var documents: std.ArrayList(Value) = .empty;

        for (sides) |side| {
            const hints = try std.mem.concat(arena, groq.Hint, &.{ rest, side });

            try documents.appendSlice(arena, try candidates(source, arena, hints, keep));
        }

        std.mem.sort(Value, documents.items, {}, documents_module.by_id);

        return documents_module.each_once(documents.items);
    }

    /// `*[filter] | order(keys)[start...end]`, or without an order: the kept records at those
    /// positions, however many the types hold. One type's are read from the store in order,
    /// a page at a time (`window_type`); of several, each type's first ones, up to `end`,
    /// put in order here. Terms, accounts and internal records in an order of their own
    /// fields are all read. Null for a read the store cannot order as the query does, which
    /// reads every candidate and sorts them.
    fn window_of(
        context: *anyopaque,
        arena: std.mem.Allocator,
        hints: []const groq.Hint,
        keep: ?groq.Keep,
        asked: groq.Window,
    ) groq.DatasetError!?[]const Value {
        const source = of(context);

        std.debug.assert(asked.start <= asked.end);

        if (hinted.either(hints)) |sides| {
            return window_united(context, arena, sides, hints, keep, asked);
        }

        const wanted = hinted.hint_values(hints, "_type");

        if (hinted.hint_values(hints, "_id") != null) {
            return null;
        }

        var found: std.ArrayList(Type) = .empty;

        for (source.types) |each| {
            if (wanted == null or hinted.holds_string(wanted.?, each.handle)) {
                try found.append(arena, each);
            }
        }

        const others = source.others_wanted(wanted) orelse return null;

        if (found.items.len == 0 and others) {
            if (source.internal_only(wanted)) |collection| {
                return source.window_internal(arena, collection, hints, keep, asked);
            }
        }

        if (found.items.len == 1 and !others) {
            return source.window_type(arena, found.items[0], hints, keep, asked);
        }

        if (found.items.len == 0 or asked.end * found.items.len > documents_max) {
            return null;
        }

        var first = asked;

        first.start = 0;

        var documents: std.ArrayList(Value) = .empty;

        for (found.items) |each| {
            const held = try source.window_type(arena, each, hints, keep, first) orelse {
                return null;
            };

            try documents.appendSlice(arena, held);
        }

        if (others) {
            try source.read_others(arena, wanted, hints, keep, asked, &documents);
        }

        std.mem.sort(Value, documents.items, asked.keys, documents_module.in_order);

        const end = @min(asked.end, documents.items.len);

        return documents.items[@min(asked.start, end)..end];
    }

    /// A window of a filter with an `||`: each side's first ones, up to the window's end,
    /// one found by several held once.
    fn window_united(
        context: *anyopaque,
        arena: std.mem.Allocator,
        sides: []const []const groq.Hint,
        hints: []const groq.Hint,
        keep: ?groq.Keep,
        asked: groq.Window,
    ) groq.DatasetError!?[]const Value {
        std.debug.assert(sides.len > 0);
        std.debug.assert(!asked.whole);

        const rest = try hinted.without_either(arena, hints);
        var documents: std.ArrayList(Value) = .empty;
        var first = asked;

        first.start = 0;

        for (sides) |side| {
            const both = try std.mem.concat(arena, groq.Hint, &.{ rest, side });
            // A side by id has no window: it is a few records, read and sorted below.
            const held = try window_of(context, arena, both, keep, first) orelse
                if (hinted.hint_values(both, "_id") != null)
                    try candidates(context, arena, both, keep)
                else
                    return null;

            try documents.appendSlice(arena, held);
        }

        std.mem.sort(Value, documents.items, asked.keys, documents_module.in_order);

        const found = documents_module.each_once(documents.items);
        const end = @min(asked.end, found.len);

        return found[@min(asked.start, end)..end];
    }

    /// Whether the types wanted include any that are no record's: a taxonomy, accounts, an
    /// internal collection. Null when one is out of reach: the read of every candidate says so.
    fn others_wanted(source: *const Source, wanted: ?[]const Value) ?bool {
        std.debug.assert(source.types.len <= 4096);

        const types = wanted orelse return source.users != .none or
            source.taxonomies.len > 0 or source.internal.len > 0;

        for (source.out_of_reach) |handle| {
            if (hinted.holds_string(types, handle)) {
                return null;
            }
        }

        if (hinted.holds_string(types, users.handle)) {
            return if (source.users == .none) null else true;
        }

        for (source.taxonomies) |each| {
            if (hinted.holds_string(types, each.handle)) {
                return true;
            }
        }

        for (source.internal) |each| {
            if (hinted.holds_string(types, each.handle)) {
                return true;
            }
        }

        return false;
    }

    /// The kept documents of the wanted types that are no record's, for a window's: every
    /// one, but for internal records in id order, read up to the window's end.
    fn read_others(
        source: *Source,
        arena: std.mem.Allocator,
        wanted: ?[]const Value,
        hints: []const groq.Hint,
        keep: ?groq.Keep,
        asked: groq.Window,
        documents: *std.ArrayList(Value),
    ) groq.DatasetError!void {
        std.debug.assert(asked.start <= asked.end);

        const field = hinted.field_hint(hints);

        const accounts = wanted == null or hinted.holds_string(wanted.?, users.handle);

        if (source.users != .none and accounts) {
            const before = documents.items.len;

            try users.read(source.ctx, arena, source.users, null, documents_max, documents);

            var kept = before;

            for (documents.items[before..]) |document| {
                if (keep == null or try keep.?.of(document)) {
                    documents.items[kept] = document;
                    kept += 1;
                }
            }

            documents.shrinkRetainingCapacity(kept);
        }

        for (source.taxonomies) |each| {
            if (wanted == null or hinted.holds_string(wanted.?, each.handle)) {
                try source.read_type(arena, .{
                    .type = each,
                    .terms = true,
                    .field = term_hint(field),
                    .keep = keep,
                }, documents);
            }
        }

        for (source.internal) |each| {
            if (wanted == null or hinted.holds_string(wanted.?, each.handle)) {
                try source.read_internal(arena, each, .{
                    .ids = null,
                    .field = field,
                    .keep = keep,
                    .most = if (asked.keys.len == 0) asked.end else null,
                }, documents);
            }
        }
    }

    /// The one internal collection a query names, and nothing else; null otherwise.
    fn internal_only(source: *const Source, wanted: ?[]const Value) ?Internal {
        std.debug.assert(source.internal.len <= 1 << 16);

        const types = wanted orelse return null;

        if (types.len != 1) {
            return null;
        }

        for (source.internal) |each| {
            if (hinted.holds_string(types, each.handle)) {
                return each;
            }
        }

        return null;
    }

    /// An internal collection's kept records at the window's positions: found in order in
    /// its values, and only those read. With a filter the values cannot say in full, each
    /// record is asked, the first ones first, until enough are kept.
    fn window_internal(
        source: *Source,
        arena: std.mem.Allocator,
        collection: Internal,
        hints: []const groq.Hint,
        keep: ?groq.Keep,
        asked: groq.Window,
    ) groq.DatasetError!?[]const Value {
        std.debug.assert(collection.handle.len > 0);

        const named: internal_window.Named = .{
            .owner = collection.owner,
            .collection = collection.collection,
        };
        const question = try internal_window.said_of(
            source.ctx,
            arena,
            named,
            hints,
            asked.keys,
        ) orelse return null;

        if (!try internal_window.admitted(source.ctx, named)) {
            return null;
        }

        try internal_window.depends(source.ctx, named);

        const whole = keep == null or (asked.whole and question.exact);
        var documents: std.ArrayList(Value) = .empty;
        var read_to: u64 = 0;
        var end: u64 = if (whole) asked.end else @max(asked.end * 2, records.list_max);

        while (true) {
            const held = try internal_window.first(source.ctx, arena, &question, end) orelse {
                return null;
            };
            const from = if (whole) asked.start else read_to;
            const ids = held[@min(from, held.len)..];

            try source.read_ids(arena, collection, ids, if (whole) null else keep, &documents);
            read_to = held.len;

            if (whole) {
                return documents.items;
            }

            if (documents.items.len >= asked.end or held.len < end) {
                break;
            }

            end *= 4;
        }

        const last = @min(asked.end, documents.items.len);

        return documents.items[@min(asked.start, last)..last];
    }

    /// An internal collection's records by id, in the order given, as documents: a page at
    /// a time in the request's scratch, the kept ones copied into `arena`.
    fn read_ids(
        source: *Source,
        arena: std.mem.Allocator,
        collection: Internal,
        ids: []const []const u8,
        keep: ?groq.Keep,
        documents: *std.ArrayList(Value),
    ) groq.DatasetError!void {
        std.debug.assert(collection.handle.len > 0);

        var start: usize = 0;

        while (start < ids.len) : (start += page_size) {
            const page = ids[start..@min(ids.len, start + page_size)];
            const scratch = try source.ctx.scratch();
            const begun = scratch.mark();
            defer scratch.rewind(begun);

            var paged = source.ctx.*;

            paged.arena = scratch.allocator();
            defer source.ctx.next_operation_id = paged.next_operation_id;

            const found = registry.SDK.dispatch(&paged, internal.Find, .{
                .plugin = collection.owner,
                .kind = collection.collection.kind,
                .ids = page,
                .limit = page_size,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotFound, error.Denied, error.Invalid => return,
                else => return error.DatasetFailed,
            };

            for (found.records) |item| {
                try source.keep_internal(arena, paged.arena, .{
                    .handle = collection.handle,
                    .item = item,
                    .keep = keep,
                }, documents);
            }

            source.read += @intCast(found.records.len);

            if (source.read > documents_max) {
                return error.TooMuchWork;
            }
        }
    }

    /// One type's kept records at the window's positions, in the store's order by the keys
    /// (`records.sorts_as_query`), record columns or id, read from its indexes a page at a
    /// time: only the records up to `end` are read, however many the type holds, and with a
    /// whole filter only those from `start` are built. Null for a type a `record.list` hook
    /// hears, a field the store orders otherwise than the query, own records only.
    fn window_type(
        source: *Source,
        arena: std.mem.Allocator,
        readable: Type,
        hints: []const groq.Hint,
        keep: ?groq.Keep,
        asked: groq.Window,
    ) groq.DatasetError!?[]const Value {
        std.debug.assert(readable.handle.len > 0);

        const ctx = source.ctx;

        // Found as any other type's; its records then come through `record.list` itself, so
        // the hook runs on the page as for any list.
        const hooked = registry.SDK.hooked(ctx, records.List, readable.handle);
        const sort = try said.sort_of(ctx, arena, readable.handle, asked.keys) orelse {
            return null;
        };
        const granted = registry.SDK.admitted(ctx, records.List, .{
            .type = readable.handle,
            .documents = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound, error.Denied, error.Invalid => return null,
            else => return error.DatasetFailed,
        };

        if (granted.record_filter.flags.own_only) {
            return null;
        }

        var read: ?records.ListRead = null;
        defer if (read) |*held| held.release();
        var statuses: std.ArrayList([]const u8) = .empty;

        // One read in every status the query reads, the same but for them.
        for (try source.clauses_read(arena, readable)) |clauses| {
            var each = records.list_read(ctx, .{
                .type = readable.handle,
                .filters = clauses,
                .documents = !hooked,
                .expand = source.expand,
                .expand_fields = source.expand_fields,
            }, &granted) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotFound, error.Denied, error.Invalid => return null,
                else => return error.DatasetFailed,
            };
            const query = each.query orelse {
                each.release();
                continue;
            };

            if (read != null and (query.statuses == null or read.?.query.?.statuses == null)) {
                each.release();
                return null;
            }

            try statuses.appendSlice(arena, query.statuses orelse &.{});

            if (read == null) {
                read = each;
            } else {
                each.release();
            }
        }

        if (read == null) {
            return &.{};
        }

        const query = &read.?.query.?;

        if (query.statuses != null) {
            query.statuses = statuses.items;
        }

        query.sort = sort;

        const exact = try said.filter(ctx, arena, readable.handle, hints, query);
        // Every record a whole filter lists is kept: none is asked.
        var positions = asked;

        positions.whole = asked.whole and exact and !hooked;

        const asking = if (asked.whole and exact) null else keep;

        return try source.window_pages(arena, &read.?, &granted, asking, positions);
    }

    /// The pages of a window read (`window_of`): from `start` when every record listed is
    /// kept, else from the first, `keep` asked of each until `end` are kept. Each page is
    /// built in the request's scratch, what it keeps copied into `arena` and the page given
    /// back; one that does not fit is read again with half as many records, down to one.
    fn window_pages(
        source: *Source,
        arena: std.mem.Allocator,
        read: *const records.ListRead,
        granted: *const Grant,
        keep: ?groq.Keep,
        asked: groq.Window,
    ) groq.DatasetError![]const Value {
        std.debug.assert(asked.start <= asked.end);

        var documents: std.ArrayList(Value) = .empty;
        const wanted: u64 = asked.end - asked.start;
        var offset: u64 = if (asked.whole) asked.start else 0;
        // Kept records before the window, still to pass over when the filter decides.
        var before: u64 = if (asked.whole) 0 else asked.start;
        // With a filter to ask, how many records a page must read is unknown: pages grow.
        // Whole documents stay at a size that fits the scratch, never read twice to find it.
        const narrow = source.fields != null and !source.expand;
        var size: u32 = page_size;
        var ceiling: u32 = if (narrow or !asked.whole) records.list_max else page_size;

        while (documents.items.len < wanted) {
            const left = wanted - documents.items.len;

            if (asked.whole) {
                size = @intCast(@min(left, ceiling));
            }

            if (offset > std.math.maxInt(u32)) {
                return error.TooMuchWork;
            }

            const kept_before = documents.items.len;
            const passed_before = before;
            const count = source.window_page(arena, read, granted, keep, .{
                .offset = @intCast(offset),
                .size = size,
            }, wanted, &before, &documents) catch |err| switch (err) {
                error.OutOfMemory => {
                    if (size == 1) {
                        return error.OutOfMemory;
                    }

                    documents.shrinkRetainingCapacity(kept_before);
                    before = passed_before;
                    ceiling = size / 2;
                    size = ceiling;
                    continue;
                },
                else => |other| return other,
            };

            source.read += count;

            if (source.read > documents_max) {
                return error.TooMuchWork;
            }

            if (count < size) {
                break;
            }

            offset += size;
            size = @min(size * 2, ceiling);
        }

        return documents.items;
    }

    /// One page of a window read: how many records it read. The first `before` kept ones
    /// are passed over, then kept ones are added until `wanted`.
    fn window_page(
        source: *Source,
        arena: std.mem.Allocator,
        read: *const records.ListRead,
        granted: *const Grant,
        keep: ?groq.Keep,
        page_asked: Window,
        wanted: u64,
        before: *u64,
        documents: *std.ArrayList(Value),
    ) groq.DatasetError!u32 {
        std.debug.assert(page_asked.size > 0 and page_asked.size <= records.list_max);

        const scratch = try source.ctx.scratch();
        const begun = scratch.mark();
        defer scratch.rewind(begun);

        const page = scratch.allocator();
        var paged = source.ctx.*;

        paged.arena = page;
        defer source.ctx.next_operation_id = paged.next_operation_id;

        var shown = records.list_page(&paged, read, granted, .{
            .offset = page_asked.offset,
            .limit = page_asked.size,
        }, source.fields) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound, error.Denied, error.Invalid => return 0,
            else => return error.DatasetFailed,
        };

        const read_count: u32 = @intCast(shown.records.len);

        if (!read.in.documents and read_count > 0) {
            shown = try source.through_hook(&paged, read, shown.records);
        }

        for (shown.records, shown.documents) |record, json| {
            // Kept whatever it holds: made once, in `arena`.
            if (keep == null and before.* == 0) {
                try documents.append(arena, try documents_module.document_of_value(arena, .{
                    .id = try arena.dupe(u8, record.id),
                    .type = try arena.dupe(u8, record.type),
                    .created_at = record.created_at,
                    .updated_at = record.updated_at,
                    .status = try arena.dupe(u8, record.status),
                }, try documents_module.value_copied(arena, json)));
                continue;
            }

            const document = try documents_module.document_of_value(page, .{
                .id = record.id,
                .type = record.type,
                .created_at = record.created_at,
                .updated_at = record.updated_at,
                .status = record.status,
            }, try groq.values.from_json(page, json));
            const kept = if (keep) |each| try each.of(document) else true;

            if (!kept) {
                continue;
            }

            if (before.* > 0) {
                before.* -= 1;
            } else if (documents.items.len < wanted) {
                try documents.append(arena, try groq.values.copy(arena, document));
            }
        }

        return read_count;
    }

    /// The records found, read through `record.list` by id: what its hooks make of them, in
    /// the order they were found in. One a hook leaves out is not there.
    fn through_hook(
        source: *Source,
        paged: *Ctx,
        read: *const records.ListRead,
        found: []const records.Record,
    ) groq.DatasetError!records.ListValues {
        std.debug.assert(found.len > 0 and found.len <= records.list_max);
        std.debug.assert(read.in.type != null);

        const page = paged.arena;
        const ids = try page.alloc([]const u8, found.len);

        for (found, ids) |record, *id| {
            id.* = record.id;
        }

        const listed = registry.SDK.dispatch(paged, records.List, .{
            .type = read.in.type,
            .ids = ids,
            .filters = read.in.filters,
            .limit = @intCast(found.len),
            .documents = true,
            .expand = source.expand,
            .expand_fields = source.expand_fields,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound, error.Denied, error.Invalid => return .{
                .records = &.{},
            },
            else => return error.DatasetFailed,
        };
        var ordered: std.ArrayList(records.Record) = .empty;
        var documents: std.ArrayList(std.json.Value) = .empty;

        for (ids) |id| {
            for (listed.records, listed.documents) |record, document| {
                if (std.mem.eql(u8, record.id, id)) {
                    try ordered.append(page, record);
                    try documents.append(page, try document.tree(page));
                    break;
                }
            }
        }

        return .{
            .records = ordered.items,
            .documents = documents.items,
        };
    }

    /// How many records the hints allow, when they are the whole filter: `_type` (record
    /// types only), `_id` and fields the store compares as the query does, counted by the
    /// store under the grant each type is read with,
    /// no record read. Null for any other hint, a type a hook on `record.list` hears, or
    /// accounts, terms and internal records: those are read and counted.
    fn count_of(
        context: *anyopaque,
        arena: std.mem.Allocator,
        hints: []const groq.Hint,
    ) groq.DatasetError!?u64 {
        const source = of(context);

        std.debug.assert(hints.len <= 64);

        const wanted = hinted.hint_values(hints, "_type") orelse return null;
        const ids = try hinted.id_list(arena, hints);

        if (hinted.hint_values(hints, "_id")) |given| {
            const every = ids != null and ids.?.len == given.len;

            if (!every) {
                return null;
            }
        }

        for (source.out_of_reach) |handle| {
            if (hinted.holds_string(wanted, handle)) {
                source.refused_type = handle;
                return error.OutOfReach;
            }
        }

        if (hinted.holds_string(wanted, users.handle)) {
            return null;
        }

        for (source.taxonomies) |each| {
            if (hinted.holds_string(wanted, each.handle)) {
                return null;
            }
        }

        if (source.internal_only(wanted)) |collection| {
            return if (ids == null) source.count_internal(arena, collection, hints) else null;
        }

        for (source.internal) |each| {
            if (hinted.holds_string(wanted, each.handle)) {
                return null;
            }
        }

        var total: u64 = 0;

        for (source.types) |each| {
            if (!hinted.holds_string(wanted, each.handle)) {
                continue;
            }

            const counted = try source.count_type(arena, each, ids, hints) orelse return null;

            total += counted;
        }

        return total;
    }

    /// An internal collection's records the hints allow, counted from its values: null when
    /// the values do not say all the hints do.
    fn count_internal(
        source: *Source,
        arena: std.mem.Allocator,
        collection: Internal,
        hints: []const groq.Hint,
    ) groq.DatasetError!?u64 {
        std.debug.assert(collection.handle.len > 0);

        const named: internal_window.Named = .{
            .owner = collection.owner,
            .collection = collection.collection,
        };
        const question = try internal_window.said_of(source.ctx, arena, named, hints, &.{}) orelse {
            return null;
        };

        if (!question.exact or !try internal_window.admitted(source.ctx, named)) {
            return null;
        }

        try internal_window.depends(source.ctx, named);

        return try internal_window.count(source.ctx, arena, &question);
    }

    /// A record type's records the read would list, counted: null when a hook hears its
    /// lists, and the records are read.
    fn count_type(
        source: *Source,
        arena: std.mem.Allocator,
        readable: Type,
        ids: ?[]const []const u8,
        hints: []const groq.Hint,
    ) groq.DatasetError!?u64 {
        std.debug.assert(readable.handle.len > 0);

        if (registry.SDK.hooked(source.ctx, records.List, readable.handle)) {
            return null;
        }

        const granted = registry.SDK.admitted(source.ctx, records.List, .{
            .type = readable.handle,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound, error.Denied, error.Invalid => return 0,
            else => return error.DatasetFailed,
        };
        var total: u64 = 0;

        for (try source.clauses_read(arena, readable)) |clauses| {
            const reading = records.list_read(source.ctx, .{
                .type = readable.handle,
                .ids = ids orelse &.{},
                .filters = clauses,
            }, &granted) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotFound, error.Denied => continue,
                error.Invalid => return null,
                else => return error.DatasetFailed,
            };
            defer reading.release();

            var query = reading.query orelse continue;

            if (!try said.filter(source.ctx, arena, readable.handle, hints, &query)) {
                return null;
            }

            const counted = store.records.count(source.ctx.db, arena, query) catch |err| {
                return if (err == error.OutOfMemory) error.OutOfMemory else error.DatasetFailed;
            };

            total += counted;
        }

        return total;
    }

    /// The statuses a type's records are read in: the live ones when the query or the type
    /// reads live only; null for what a list shows.
    fn statuses_of(source: *const Source, readable: Type) ?[]const []const u8 {
        std.debug.assert(readable.handle.len > 0);
        std.debug.assert(source.live_statuses.len <= 64);

        if (readable.own) {
            return null;
        }

        if (source.live) |statuses| {
            return statuses;
        }

        return if (readable.live_only) source.live_statuses else null;
    }

    fn read_type(
        source: *Source,
        arena: std.mem.Allocator,
        asked: Read,
        documents: *std.ArrayList(Value),
    ) groq.DatasetError!void {
        var read = asked;
        var granted: Grant = undefined;

        // A type's records come through `record.list` as the caller may read them: asked
        // once, then read page after page under that grant, its documents kept as values.
        // A type a hook on `record.list` hears is read through the operation itself, each
        // page, so the hook runs as for any list.
        if (!read.terms and !registry.SDK.hooked(source.ctx, records.List, read.type.handle)) {
            granted = registry.SDK.admitted(source.ctx, records.List, .{
                .type = read.type.handle,
                .documents = true,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotFound, error.Denied, error.Invalid => return,
                else => return error.DatasetFailed,
            };
            read.granted = &granted;
        }

        const filter_value = if (read.field) |hint|
            hinted.text_of(arena, hint.values[0]) catch null
        else
            null;

        for (try source.clauses_read(arena, read.type)) |clauses| {
            try source.read_pages(arena, read, .{
                .value = filter_value,
                .clauses = clauses,
            }, documents);
        }
    }

    /// The status and owner clauses a type's records are read under, one read each: each
    /// status read, or what a list shows (and the trash, when asked for too).
    fn clauses_read(
        source: *const Source,
        arena: std.mem.Allocator,
        readable: Type,
    ) groq.DatasetError![]const []const []const u8 {
        std.debug.assert(readable.handle.len > 0);

        var reads: std.ArrayList([]const []const u8) = .empty;
        const own = if (source.owner) |user_id|
            try std.fmt.allocPrint(arena, "created:by:{s}", .{user_id})
        else
            null;

        if (source.statuses_of(readable)) |statuses| {
            for (statuses) |status| {
                const clause = try std.fmt.allocPrint(arena, "status:is:{s}", .{status});

                try reads.append(arena, try clauses_of(arena, clause, own));
            }

            return reads.items;
        }

        try reads.append(arena, try clauses_of(arena, null, own));

        if (source.trashed) {
            try reads.append(arena, try clauses_of(arena, "status:is:trashed", own));
        }

        return reads.items;
    }

    /// What `record.list` is asked for one page of a type's records.
    fn list_in(source: *const Source, read: Read, filter: Filter, window: Window) records.List.In {
        std.debug.assert(read.type.handle.len > 0);
        std.debug.assert(window.size > 0);

        return .{
            .type = read.type.handle,
            .ids = read.ids orelse &.{},
            .filters = filter.clauses,
            .filter_field = if (filter.value != null) read.field.?.attribute else null,
            .filter_value = filter.value,
            .order = .created_desc,
            .limit = window.size,
            .offset = window.offset,
            .documents = true,
            .expand = source.expand,
            .expand_fields = source.expand_fields,
        };
    }

    /// A type's records a page at a time, each page in the request's scratch: its documents
    /// are built there, the ones `keep` keeps copied into `arena`, and the page given back.
    /// Read under one grant, the list is worked out once and each page picks up after the
    /// last id read. A page that does not fit (records with many virtual children) is read
    /// again with half as many records, down to one.
    fn read_pages(
        source: *Source,
        arena: std.mem.Allocator,
        asked: Read,
        filter: Filter,
        documents: *std.ArrayList(Value),
    ) groq.DatasetError!void {
        std.debug.assert(asked.type.handle.len > 0);
        std.debug.assert(filter.value == null or asked.field != null);

        var read = asked;
        var found: ?[]const []const u8 = null;
        var prepared: records.ListRead = undefined;
        var prepared_made = false;
        // Its statements finalized when the pages are done, however they end.
        defer if (prepared_made) prepared.release();
        const narrow = source.fields != null and !source.expand and !read.terms;
        const first: u32 = if (narrow) page_size_narrow else page_size_first;
        var window: Window = .{
            .offset = 0,
            .size = if (read.terms) page_size else first,
        };
        // Pages grow while each would still take at most half the scratch at the most any
        // page took a record (records differ: one page's may weigh five of another's);
        // never again to a size that once ran past it.
        const growing = !read.terms;
        var ceiling: u32 = page_size_narrow;
        var heaviest: u64 = 1;
        // Full pages read: the first one's weight, its fixed share spread over a few records,
        // sizes only the second, whose own replaces it.
        var full_pages: u32 = 0;

        if (read.granted) |granted| {
            const in = source.list_in(read, filter, window);

            prepared = records.list_read(source.ctx, in, granted) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotFound, error.Denied, error.Invalid => return,
                else => return error.DatasetFailed,
            };
            prepared_made = true;

            if (prepared.query) |*query| {
                _ = try said.filter(source.ctx, arena, read.type.handle, read.ranges, query);
                // More than a query may read is refused before any of it is read, not after.
                const connection = source.ctx.db;
                const known = store.records.count_at_once(connection, arena, query.*);
                const counted = known catch |err| {
                    return if (err == error.OutOfMemory)
                        error.OutOfMemory
                    else
                        error.DatasetFailed;
                };

                if (counted != null and source.read + counted.? > documents_max) {
                    return error.TooMuchWork;
                }

                // Narrowed by a field, the matches are found once, not again every page.
                if (query.filters.len > 0 and query.ids == null) {
                    const most = documents_max + 1;
                    const held = store.records.ids_of(connection, arena, query.*, most);

                    found = held catch |err| {
                        return if (err == error.OutOfMemory)
                            error.OutOfMemory
                        else
                            error.DatasetFailed;
                    };

                    if (source.read + found.?.len > documents_max) {
                        return error.TooMuchWork;
                    }
                }
            }

            read.prepared = &prepared;
            window.after = "";
        }

        while (source.read <= documents_max) {
            const before = documents.items.len;

            if (found) |ids| {
                if (window.offset >= ids.len) {
                    return;
                }

                window.after = "";
                window.ids = ids[window.offset..@min(ids.len, window.offset + window.size)];
            }

            const reading = source.read_page(arena, read, filter, window, documents);
            const paged = reading catch |err| switch (err) {
                error.OutOfMemory => {
                    if (window.size == 1) {
                        return error.OutOfMemory;
                    }

                    documents.shrinkRetainingCapacity(before);
                    ceiling = window.size - 1;
                    window.size /= 2;
                    continue;
                },
                else => |other| return other,
            };

            source.read += paged.count;

            if (source.read > documents_max) {
                return error.TooMuchWork;
            }

            if (found == null and paged.count < window.size) {
                return;
            }

            window.offset += window.size;

            if (window.after != null) {
                window.after = paged.last;
            }

            if (growing and paged.count > 0) {
                const each = (@as(u64, paged.taken) + paged.count - 1) / paged.count;

                full_pages += 1;
                heaviest = if (full_pages <= 2) each else @max(heaviest, each);
                window.size = @min(ceiling, grown(window.size, paged.room, heaviest));
            }
        }

        return error.TooMuchWork;
    }

    /// One page (`page_of`), and the most of the scratch it took.
    fn read_page(
        source: *Source,
        arena: std.mem.Allocator,
        read: Read,
        filter: Filter,
        window: Window,
        documents: *std.ArrayList(Value),
    ) groq.DatasetError!Paged {
        std.debug.assert(window.size > 0 and window.size <= page_size_narrow);

        const scratch = try source.ctx.scratch();
        const begun = scratch.measure();
        var paged = source.page_of(arena, read, filter, window, documents) catch |err| {
            _ = scratch.taken(begun);
            return err;
        };

        paged.taken = scratch.taken(begun);
        // A caller working in the scratch already holds what lies below the page.
        paged.room = @intCast(scratch.fixed.buffer.len - begun.index);

        return paged;
    }

    /// One page: how many records it read, and the last one's id (in `arena`).
    fn page_of(
        source: *Source,
        arena: std.mem.Allocator,
        read: Read,
        filter: Filter,
        window: Window,
        documents: *std.ArrayList(Value),
    ) groq.DatasetError!Paged {
        std.debug.assert(window.size > 0 and window.size <= page_size_narrow);

        const scratch = try source.ctx.scratch();
        const begun = scratch.mark();
        defer scratch.rewind(begun);

        const page = scratch.allocator();
        var paged = source.ctx.*;

        paged.arena = page;
        defer source.ctx.next_operation_id = paged.next_operation_id;

        if (read.terms) {
            return .{
                .count = try source.read_terms_page(&paged, arena, read, filter, window, documents),
            };
        }

        // A read that keeps every record reads its documents straight into `arena`, made
        // once there, not in the page and then copied.
        const lasting: ?std.mem.Allocator = if (read.keep == null) arena else null;
        const reading = source.list_of(&paged, read, filter, window, lasting);
        const listed = reading catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound, error.Denied, error.Invalid => return .{
                .count = 0,
            },
            else => return error.DatasetFailed,
        };

        std.debug.assert(listed.records.len <= window.size);
        std.debug.assert(listed.documents.len == listed.records.len);

        if (listed.lasting) {
            try documents.ensureUnusedCapacity(arena, listed.records.len);

            for (listed.records, listed.documents) |record, fields| {
                documents.appendAssumeCapacity(try documents_module.document_of_value(arena, .{
                    .id = try arena.dupe(u8, record.id),
                    .type = try arena.dupe(u8, record.type),
                    .created_at = record.created_at,
                    .updated_at = record.updated_at,
                    .status = try arena.dupe(u8, record.status),
                }, fields));
            }
        } else for (listed.records, listed.documents) |record, json| {
            const document = try documents_module.document_of_value(page, .{
                .id = record.id,
                .type = record.type,
                .created_at = record.created_at,
                .updated_at = record.updated_at,
                .status = record.status,
            }, json);
            const kept = if (read.keep) |keep| try keep.of(document) else true;

            if (kept) {
                try documents.append(arena, try groq.values.copy(arena, document));
            }
        }

        const last = if (listed.records.len > 0)
            try arena.dupe(u8, listed.records[listed.records.len - 1].id)
        else
            null;

        return .{
            .count = @intCast(listed.records.len),
            .last = last,
        };
    }

    /// A page's records with their fields as query values: from the read worked out once,
    /// or, for a type a hook hears, through `record.list` itself. With `lasting`, the read's
    /// documents are made there, every string copied in (`Listed.lasting`).
    fn list_of(
        source: *Source,
        paged: *Ctx,
        read: Read,
        filter: Filter,
        window: Window,
        lasting: ?std.mem.Allocator,
    ) sdk.Error!Listed {
        std.debug.assert(window.size > 0);

        const page = paged.arena;

        if (read.prepared) |prepared| {
            const shown = try records.list_page(paged, prepared, read.granted.?, .{
                .after = window.after,
                .ids = window.ids,
                .limit = window.size,
            }, source.fields);
            const into = lasting orelse page;
            const fields = try into.alloc(Value, shown.documents.len);

            for (shown.documents, fields) |json, *value| {
                value.* = if (lasting) |memory|
                    try documents_module.value_copied(memory, json)
                else
                    try groq.values.from_json(page, json);
            }

            return .{
                .records = shown.records,
                .documents = fields,
                .lasting = lasting != null,
            };
        }

        const in = source.list_in(read, filter, window);
        const listed = try registry.SDK.dispatch(paged, records.List, in);
        const fields = try page.alloc(Value, listed.documents.len);

        for (listed.documents, fields) |document, *value| {
            // Read straight into the query's values: the document crosses in one walk.
            value.* = @import("query_dataset/free_values.zig").read(page, .{
                .bytes = document.bytes,
            }) catch |err| {
                return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
            };
        }

        return .{
            .records = listed.records,
            .documents = fields,
        };
    }

    /// One page of a taxonomy's terms, through `term.list` as `paged` (whose arena is the
    /// page's): each a document of the taxonomy's `_type`, the ones `keep` keeps copied into
    /// `arena`. How many terms it read.
    fn read_terms_page(
        source: *Source,
        paged: *Ctx,
        arena: std.mem.Allocator,
        read: Read,
        filter: Filter,
        window: Window,
        documents: *std.ArrayList(Value),
    ) groq.DatasetError!u32 {
        std.debug.assert(read.terms);
        std.debug.assert(window.size > 0 and window.size <= page_size);
        std.debug.assert(source.ctx.now_ms >= 0);

        const listed = registry.SDK.dispatch(paged, terms.List, .{
            .taxonomy = read.type.handle,
            .ids = read.ids orelse &.{},
            .filters = filter.clauses,
            .filter_field = if (filter.value != null) read.field.?.attribute else null,
            .filter_value = filter.value,
            .order = .created_desc,
            .limit = window.size,
            .offset = window.offset,
            .documents = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound, error.Denied, error.Invalid => return 0,
            else => return error.DatasetFailed,
        };

        std.debug.assert(listed.terms.len <= window.size);

        for (listed.terms, listed.documents) |term, text| {
            const document = try documents_module.document_of(paged.arena, .{
                .id = term.id,
                .type = term.type,
                .created_at = term.created_at,
                .updated_at = term.updated_at,
                .status = term.status,
                .term = .{
                    .parent = try source.parent_shown(paged.arena, read.type, term.id),
                },
            }, text);
            const kept = if (read.keep) |keep| try keep.of(document) else true;

            if (kept) {
                try documents.append(arena, try groq.values.copy(arena, document));
            }
        }

        return @intCast(listed.terms.len);
    }

    /// The term above `id`, when the read reads it too (in the statuses it reads); else
    /// null, as a taxonomy's tree puts a term under a parent not shown at its root.
    fn parent_shown(
        source: *Source,
        arena: std.mem.Allocator,
        readable: Type,
        id: []const u8,
    ) groq.DatasetError!?[]const u8 {
        std.debug.assert(id.len > 0);
        std.debug.assert(readable.handle.len > 0);

        const connection = source.ctx.db;
        const above = store.terms.parent_of(connection, arena, id) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.DatasetFailed,
        };
        const parent = above orelse return null;

        if (std.mem.eql(u8, parent, id)) {
            return null;
        }

        const statuses = source.statuses_of(readable) orelse return parent;
        const row = store.terms.get(connection, arena, parent) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.DatasetFailed,
        };
        const found = row orelse return null;

        for (statuses) |status| {
            if (std.mem.eql(u8, status, found.status)) {
                return parent;
            }
        }

        return null;
    }

    /// Every record of an internal collection the hints allow, found by their values: false
    /// when the values say nothing of them, and every record is read.
    fn found_internal(
        source: *Source,
        arena: std.mem.Allocator,
        collection: Internal,
        hints: []const groq.Hint,
        keep: ?groq.Keep,
        documents: *std.ArrayList(Value),
    ) groq.DatasetError!bool {
        std.debug.assert(collection.handle.len > 0);

        const named: internal_window.Named = .{
            .owner = collection.owner,
            .collection = collection.collection,
        };
        const question = try internal_window.said_of(source.ctx, arena, named, hints, &.{}) orelse {
            return false;
        };

        if (question.asked.filters.len == 0) {
            return false;
        }

        if (!try internal_window.admitted(source.ctx, named)) {
            return true;
        }

        try internal_window.depends(source.ctx, named);

        const end = documents_max;
        const held = try internal_window.first(source.ctx, arena, &question, end) orelse {
            return false;
        };

        if (held.len == end) {
            return error.TooMuchWork;
        }

        try source.read_ids(arena, collection, held, keep, documents);

        return true;
    }

    /// An internal collection's records: the ids named, else a page at a time, narrowed by
    /// the hinted field when the collection indexes it.
    fn read_internal(
        source: *Source,
        arena: std.mem.Allocator,
        collection: Internal,
        read: InternalRead,
        documents: *std.ArrayList(Value),
    ) groq.DatasetError!void {
        std.debug.assert(collection.handle.len > 0);

        if (read.ids) |wanted| {
            for (wanted) |id| {
                const got = registry.SDK.dispatch(source.ctx, internal.Get, .{
                    .plugin = collection.owner,
                    .kind = collection.collection.kind,
                    .id = id,
                }) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.NotFound, error.Denied, error.Invalid => continue,
                    else => return error.DatasetFailed,
                };

                try source.keep_internal(arena, arena, .{
                    .handle = collection.handle,
                    .item = got,
                    .keep = read.keep,
                }, documents);
            }

            return;
        }

        const hint = read.field;
        const indexed = if (hint) |given|
            model.internal_record.indexes(collection.collection, given.attribute)
        else
            false;
        const value = if (indexed) hinted.text_of(arena, hint.?.values[0]) catch null else null;
        // Each page goes on after the last record read, by id: the order a window reads in.
        var after: []const u8 = "";
        const begun_at = documents.items.len;

        while (true) {
            const scratch = try source.ctx.scratch();
            const begun = scratch.mark();
            defer scratch.rewind(begun);

            var paged = source.ctx.*;

            paged.arena = scratch.allocator();
            defer source.ctx.next_operation_id = paged.next_operation_id;

            const found = registry.SDK.dispatch(&paged, internal.Find, .{
                .plugin = collection.owner,
                .kind = collection.collection.kind,
                .field = if (value != null) hint.?.attribute else null,
                .value = value,
                .limit = page_size,
                .oldest = true,
                .after = after,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotFound, error.Denied, error.Invalid => return,
                else => return error.DatasetFailed,
            };

            for (found.records) |item| {
                try source.keep_internal(arena, paged.arena, .{
                    .handle = collection.handle,
                    .item = item,
                    .keep = read.keep,
                }, documents);
            }

            source.read += @intCast(found.records.len);

            if (source.read > documents_max) {
                return error.TooMuchWork;
            }

            if (found.records.len < page_size) {
                return;
            }

            if (read.most != null and documents.items.len - begun_at >= read.most.?) {
                return;
            }

            after = try arena.dupe(u8, found.records[found.records.len - 1].id);
        }
    }

    /// An internal record as a document, built in `page`, copied into `arena` when kept.
    fn keep_internal(
        source: *Source,
        arena: std.mem.Allocator,
        page: std.mem.Allocator,
        read: InternalItem,
        documents: *std.ArrayList(Value),
    ) groq.DatasetError!void {
        std.debug.assert(source.ctx.now_ms >= 0);
        std.debug.assert(read.handle.len > 0);

        const item = read.item;
        const document = try documents_module.document_of(page, .{
            .id = item.id,
            .type = read.handle,
            .created_at = item.created_at,
            .updated_at = item.updated_at,
        }, item.document);
        const kept = if (read.keep) |wanted| try wanted.of(document) else true;

        if (kept) {
            try documents.append(arena, try groq.values.copy(arena, document));
        }
    }

    fn find(
        context: *anyopaque,
        arena: std.mem.Allocator,
        id: []const u8,
    ) groq.DatasetError!groq.Found {
        const source = of(context);

        if (id.len == 0 or id.len > 64) {
            return .missing;
        }

        // The query's own arena holds what was found for as long as the query runs.
        if (source.followed.get(id)) |known| {
            return known;
        }

        const found = try source.find_new(arena, id);
        const key = try arena.dupe(u8, id);

        try source.followed.put(arena, key, found);

        std.debug.assert(source.followed.count() > 0);

        return found;
    }

    fn find_new(
        source: *Source,
        arena: std.mem.Allocator,
        id: []const u8,
    ) groq.DatasetError!groq.Found {
        std.debug.assert(id.len > 0 and id.len <= 64);

        if (source.users != .none) {
            if (try users.one(source.ctx, arena, source.users, id)) |account| {
                return .{
                    .document = account,
                };
            }
        }

        const ids = try arena.alloc([]const u8, 1);

        ids[0] = id;

        const stored = store.records.get(source.ctx.db, arena, id) catch return error.DatasetFailed;

        if (stored == null) {
            return source.find_term(arena, id);
        }

        const row = stored.?;
        const readable = type_named(source.types, row.type) orelse {
            return restricted(source, arena, id, .{
                .unreadable = "type",
            });
        };
        var found: std.ArrayList(Value) = .empty;

        try source.read_type(arena, .{
            .type = readable,
            .ids = ids,
        }, &found);

        if (found.items.len == 1) {
            return .{
                .document = found.items[0],
            };
        }

        const read_in = source.statuses_of(readable);
        const statuses = read_in orelse return restricted(source, arena, id, .{
            .unreadable = "owner",
        });
        var live = false;

        for (statuses) |status| {
            live = live or std.mem.eql(u8, status, row.status);
        }

        return restricted(source, arena, id, .{
            .unreadable = if (live) "owner" else "status",
        });
    }

    /// A term a reference names (a record filed under it): its document when its taxonomy
    /// is readable and the term is read in the statuses the query reads; else what stands
    /// in its place, as for a record.
    fn find_term(
        source: *Source,
        arena: std.mem.Allocator,
        id: []const u8,
    ) groq.DatasetError!groq.Found {
        std.debug.assert(id.len > 0 and id.len <= 64);

        const stored = store.terms.get(source.ctx.db, arena, id) catch {
            return error.DatasetFailed;
        };
        const row = stored orelse return restricted(source, arena, id, .missing);
        const readable = type_named(source.taxonomies, row.type) orelse {
            return restricted(source, arena, id, .{
                .unreadable = "type",
            });
        };
        const ids = try arena.alloc([]const u8, 1);
        var found: std.ArrayList(Value) = .empty;

        ids[0] = id;

        try source.read_type(arena, .{
            .type = readable,
            .terms = true,
            .ids = ids,
        }, &found);

        if (found.items.len == 1) {
            return .{
                .document = found.items[0],
            };
        }

        return restricted(source, arena, id, .{
            .unreadable = "status",
        });
    }

    /// A reference the reader may not follow: what stands in its place (its type and why),
    /// else `otherwise` (not published yet).
    fn restricted(
        source: *Source,
        arena: std.mem.Allocator,
        id: []const u8,
        otherwise: groq.Found,
    ) groq.DatasetError!groq.Found {
        std.debug.assert(id.len > 0);
        std.debug.assert(otherwise != .document);

        const reach = @import("reach.zig");
        const why = reach.explain(source.ctx, source.granted, id) catch return error.DatasetFailed;

        if (why.reason == null) {
            return otherwise;
        }

        const json = try reach.payload(arena, why);

        return .{
            .document = try groq.values.from_json(arena, json),
        };
    }
};

/// A field hint as a taxonomy's terms are narrowed by: none on `parent`, which is where the
/// term sits, not one of its fields; the filter still keeps only the terms it matches.
fn term_hint(field: ?groq.Hint) ?groq.Hint {
    const hint = field orelse return null;

    std.debug.assert(hint.attribute.len > 0);

    return if (std.mem.eql(u8, hint.attribute, "parent")) null else hint;
}

/// What one type's read asks for: its ids, one field's value, and what to keep.
const Read = struct {
    type: Type,
    /// A taxonomy's terms, read through `term.list`, rather than a type's records.
    terms: bool = false,
    ids: ?[]const []const u8 = null,
    field: ?groq.Hint = null,
    /// What the filter says of fields' ranges (`rating > 4`).
    ranges: []const groq.Hint = &.{},
    keep: ?groq.Keep = null,
    /// What `record.list` lets the caller read of the type, asked once for every page.
    granted: ?*const Grant = null,
    /// The read worked out once under that grant, each page then read after the last.
    prepared: ?*const records.ListRead = null,
};

/// One internal record read: its collection's full name, the record, what to keep.
const InternalItem = struct {
    handle: []const u8,
    item: internal.Item,
    keep: ?groq.Keep,
};

/// What an internal collection's read asks for: its ids, one field's value, what to keep.
const InternalRead = struct {
    ids: ?[]const []const u8,
    field: ?groq.Hint,
    keep: ?groq.Keep,
    /// Only the first of them by id, this many.
    most: ?u64 = null,
};

/// What every page of a read filters on: one field's value, the status and owner clauses.
const Filter = struct {
    value: ?[]const u8,
    clauses: []const []const u8,
};

const Window = struct {
    offset: u32,
    size: u32,
    /// Read after this id, in id order, instead of at `offset`: a read worked out once.
    after: ?[]const u8 = null,
    /// These records, found before.
    ids: ?[]const []const u8 = null,
};

/// A page read: how many records, and the last one's id when it pages by id.
const Paged = struct {
    count: u32,
    last: ?[]const u8 = null,
    /// The most of the scratch the page took, and all it had to take.
    taken: u32 = 0,
    room: u32 = 0,
};

/// The next page's size after a full one: as many records as take half the scratch (`room`)
/// at `each` a record, never fewer than before nor more than a list gives.
fn grown(size: u32, room: u32, each: u64) u32 {
    std.debug.assert(size > 0 and size <= page_size_narrow);
    std.debug.assert(each > 0);

    const fits: u64 = room / 2 / each;

    return @intCast(std.math.clamp(fits, size, page_size_narrow));
}

/// A page's records and each one's fields, as query values.
const Listed = struct {
    records: []const records.Record,
    documents: []const Value,
    /// The documents are in the read's own memory already, every string with them.
    lasting: bool = false,
};

fn clauses_of(
    arena: std.mem.Allocator,
    status: ?[]const u8,
    own: ?[]const u8,
) error{OutOfMemory}![]const []const u8 {
    var clauses: std.ArrayList([]const u8) = .empty;

    if (status) |clause| {
        try clauses.append(arena, clause);
    }

    if (own) |clause| {
        try clauses.append(arena, clause);
    }

    return clauses.items;
}

fn type_named(types: []const Type, handle: []const u8) ?Type {
    std.debug.assert(handle.len > 0);

    for (types) |each| {
        if (std.mem.eql(u8, each.handle, handle)) {
            return each;
        }
    }

    return null;
}
