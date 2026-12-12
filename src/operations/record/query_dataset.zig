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
const hinted = @import("query_dataset/hints.zig");
const documents_module = @import("query_dataset/documents.zig");
const users = @import("query_dataset/users.zig");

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

    /// `*[_type == "<type>" …] | order(field)[start...end]`, or without an order: the kept
    /// records at those positions, in the store's order by the field
    /// (`records.sorts_as_query`), a record column or id, read from its index a page at a time:
    /// only the records up to `end` are read, however many the type holds, and with a whole
    /// filter only those from `start` are built. Null for any other read (several types, `_id`
    /// hints, a type a `record.list` hook hears, a field the store orders otherwise than the
    /// query, own records only, reads in several statuses), which reads every candidate and sorts
    /// them.
    fn window_of(
        context: *anyopaque,
        arena: std.mem.Allocator,
        hints: []const groq.Hint,
        keep: ?groq.Keep,
        asked: groq.Window,
    ) groq.DatasetError!?[]const Value {
        const source = of(context);

        std.debug.assert(asked.start <= asked.end);

        if (asked.keys.len > 1 or hints.len != 1) {
            return null;
        }

        const types = hinted.hint_values(hints, "_type") orelse return null;

        if (types.len != 1 or types[0] != .string) {
            return null;
        }

        const readable = type_named(source.types, types[0].string) orelse return null;
        // Without an order, records are in id order: the order they were made in.
        const key: groq.OrderKey = if (asked.keys.len == 1) asked.keys[0] else .{
            .attribute = "_id",
        };
        const ctx = source.ctx;

        if (registry.SDK.hooked(ctx, records.List, readable.handle)) {
            return null;
        }

        const column = column_of(key.attribute);
        const sorted = column != null or records.sorts_as_query(
            ctx,
            readable.handle,
            key.attribute,
        ) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.DatasetFailed;
        };

        if (!sorted) {
            return null;
        }

        const reads = try source.clauses_read(arena, readable);

        if (reads.len != 1) {
            return null;
        }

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

        const sort = if (key.descending)
            try std.fmt.allocPrint(arena, "-{s}", .{key.attribute})
        else
            key.attribute;
        var read = records.list_read(ctx, .{
            .type = readable.handle,
            .filters = reads[0],
            .sort = if (column == null) sort else null,
            .documents = true,
            .expand = source.expand,
            .expand_fields = source.expand_fields,
        }, &granted) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound, error.Denied, error.Invalid => return null,
            else => return error.DatasetFailed,
        };
        defer read.release();

        // The query's order: a record without the field holds null, after every value,
        // and so first when the order is reversed.
        if (read.query) |*query| {
            if (column) |own| {
                query.sort = .{
                    .field = "",
                    .column = own,
                    .descending = key.descending,
                };
            } else {
                query.sort.?.missing_first = key.descending;
            }
        }

        // Every record a whole filter lists is kept: none is asked.
        const asking = if (asked.whole) null else keep;

        return try source.window_pages(arena, &read, &granted, asking, asked);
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

        const shown = records.list_page(&paged, read, granted, .{
            .offset = page_asked.offset,
            .limit = page_asked.size,
        }, source.fields) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound, error.Denied, error.Invalid => return 0,
            else => return error.DatasetFailed,
        };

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

        return @intCast(shown.records.len);
    }

    /// How many records the hints allow, when they are the whole filter: `_type` (record
    /// types only) and `_id`, counted by the store under the grant each type is read with,
    /// no record read. Null for any other hint, a type a hook on `record.list` hears, or
    /// accounts, terms and internal records: those are read and counted.
    fn count_of(
        context: *anyopaque,
        arena: std.mem.Allocator,
        hints: []const groq.Hint,
    ) groq.DatasetError!?u64 {
        const source = of(context);

        std.debug.assert(hints.len <= 64);

        for (hints) |hint| {
            const known = std.mem.eql(u8, hint.attribute, "_type") or
                std.mem.eql(u8, hint.attribute, "_id");

            if (!known) {
                return null;
            }
        }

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

            const counted = try source.count_type(arena, each, ids) orelse return null;

            total += counted;
        }

        return total;
    }

    /// A record type's records the read would list, counted: null when a hook hears its
    /// lists, and the records are read.
    fn count_type(
        source: *Source,
        arena: std.mem.Allocator,
        readable: Type,
        ids: ?[]const []const u8,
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
            const counted = records.list_count(source.ctx, .{
                .type = readable.handle,
                .ids = ids orelse &.{},
                .filters = clauses,
            }, &granted) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotFound, error.Denied => continue,
                error.Invalid => return null,
                else => return error.DatasetFailed,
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
            read.prepared = &prepared;
            window.after = "";
        }

        while (source.read <= documents_max) {
            const before = documents.items.len;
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

            if (paged.count < window.size) {
                return;
            }

            window.offset += window.size;

            if (window.after != null) {
                window.after = paged.last;
            }

            if (growing) {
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
        var offset: u32 = 0;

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
                .offset = offset,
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

            offset += page_size;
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

/// The record column a query's `_id`, `_createdAt` or `_updatedAt` reads; null for a field.
fn column_of(attribute: []const u8) ?store.documents.Sort.Column {
    std.debug.assert(attribute.len <= 64 << 10);

    if (std.mem.eql(u8, attribute, "_id")) {
        return .id;
    }

    if (std.mem.eql(u8, attribute, "_createdAt")) {
        return .created;
    }

    return if (std.mem.eql(u8, attribute, "_updatedAt")) .updated else null;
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
