//! The live documents of a page of listed records, read together: one query for all their
//! values, then each assembled with its type's fields. What a list asks for when it shows
//! documents, instead of one read per record.

const std = @import("std");
const sdk = @import("../../sdk.zig");
const model = @import("../../model.zig");
const registry = @import("../../server/registry.zig");
const store = @import("../../store.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const Record = store.documents.Record;

/// The fields each record's reader is told were left out (`restricted`), by record id.
pub const Told = std.StringHashMapUnmanaged([]const []const u8);

/// The types of a page of records, each found once for the read and handed to every step
/// that works on the page's documents (assembling, dimensions, virtual fields).
pub const Types = struct {
    ids: [types_max][]const u8 = undefined,
    defs: [types_max]model.content_type.Def = undefined,
    len: u32 = 0,

    pub const types_max = 16;

    /// The type `type_id` names, when the read found it already.
    pub fn known(types: *const Types, type_id: []const u8) ?model.content_type.Def {
        std.debug.assert(types.len <= types_max);
        std.debug.assert(type_id.len > 0);

        for (types.ids[0..types.len], types.defs[0..types.len]) |id, def| {
            if (std.mem.eql(u8, id, type_id)) {
                return def;
            }
        }

        return null;
    }

    /// Kept for the read's later steps; past `types_max` types they find their own.
    pub fn keep(types: *Types, type_id: []const u8, def: model.content_type.Def) void {
        std.debug.assert(type_id.len > 0);
        std.debug.assert(def.handle.len > 0);

        if (types.len == types_max or types.known(type_id) != null) {
            return;
        }

        types.ids[types.len] = type_id;
        types.defs[types.len] = def;
        types.len += 1;
    }
};

pub fn Of(comptime Domain: type) type {
    return struct {
        const values = Domain.values;
        const definitions = Domain.definition;

        /// Each record's live document, in the records' order; the types found kept in
        /// `types` for the read's later steps.
        pub fn values_of(
            ctx: *Ctx,
            records: []const Record,
            told: ?*Told,
            types: *Types,
            only: ?[]const []const u8,
        ) Error![]std.json.Value {
            return values_in(ctx, records, values.live, told, types, only);
        }

        /// What an editor sees: the pending copy of a record with unpublished changes, the
        /// live document of the others and of a type `granted` reads live only.
        pub fn edit_values_of(
            ctx: *Ctx,
            granted: *const sdk.Grant,
            records: []const Record,
            told: ?*Told,
            types: *Types,
            only: ?[]const []const u8,
        ) Error![]std.json.Value {
            std.debug.assert(records.len <= 1024);

            const live = try values_in(ctx, records, values.live, told, types, only);
            var changed: std.ArrayList(Record) = .empty;
            const pending_of = try ctx.arena.alloc(bool, records.len);

            for (records, pending_of) |record, *pending| {
                pending.* = record.changed and !try live_only(ctx, granted, record);

                if (pending.*) {
                    changed.append(ctx.arena, record) catch return error.OutOfMemory;
                }
            }

            if (changed.items.len == 0) {
                return live;
            }

            const pending = try values_in(ctx, changed.items, values.pending, told, types, only);
            var next: u32 = 0;

            for (pending_of, live) |is_pending, *document| {
                if (is_pending) {
                    document.* = pending[next];
                    next += 1;
                }
            }

            return live;
        }

        fn live_only(ctx: *Ctx, granted: *const sdk.Grant, record: Record) Error!bool {
            std.debug.assert(record.id.len > 0);

            if (!granted.record_filter.flags.live_only) {
                return false;
            }

            const type_row = try definitions.find(ctx, record.type_id) orelse return true;

            return granted.live_only_on(type_row.def.handle, type_row.def.public);
        }

        fn values_in(
            ctx: *Ctx,
            records: []const Record,
            slot: []const u8,
            told: ?*Told,
            types: *Types,
            only: ?[]const []const u8,
        ) Error![]std.json.Value {
            std.debug.assert(records.len <= 1024);
            std.debug.assert(ctx.now_ms >= 0);

            const ids = ctx.arena.alloc([]const u8, records.len) catch return error.OutOfMemory;

            for (records, ids) |record, *id| {
                id.* = record.id;
            }

            const owned = try values.read_many(ctx.db, ctx.arena, ids, slot, only);
            const grouped = try group(ctx, owned);
            const documents = ctx.arena.alloc(std.json.Value, records.len) catch {
                return error.OutOfMemory;
            };
            var narrowed: Types = .{};

            for (records, documents) |record, *document| {
                const cached_def = types.known(record.type_id) orelse blk: {
                    const found = try definitions.find(ctx, record.type_id) orelse {
                        return error.NotFound;
                    };

                    types.keep(record.type_id, found.def);

                    break :blk found.def;
                };
                // Only the fields a reader names are assembled, sealed ones opened.
                const def = if (only) |wanted| narrowed.known(record.type_id) orelse blk: {
                    const made = try narrowed_to(ctx.arena, cached_def, wanted);

                    narrowed.keep(record.type_id, made);

                    break :blk made;
                } else cached_def;

                const stored = grouped.get(record.id) orelse &.{};
                const rows = try @import("sealing.zig").opened(ctx, def, record.id, stored);
                var parsed = try model.document.assemble(
                    registry.kinds(ctx),
                    ctx.arena,
                    def.fields,
                    rows,
                );

                const names = try @import("visibility.zig").strip_record(
                    ctx,
                    def.fields,
                    record.id,
                    &parsed,
                );

                if (told) |into| {
                    into.put(ctx.arena, record.id, names) catch return error.OutOfMemory;
                }

                document.* = parsed;
            }

            return documents;
        }

        /// The type with only the fields `names` names: what a reader that reads no others
        /// (a query naming its fields) has assembled.
        fn narrowed_to(
            arena: std.mem.Allocator,
            def: model.content_type.Def,
            names: []const []const u8,
        ) Error!model.content_type.Def {
            std.debug.assert(def.fields.len <= model.field.fields_max);
            std.debug.assert(names.len < 1 << 16);

            var fields: std.ArrayList(model.field.Def) = .empty;

            for (def.fields) |field| {
                for (names) |name| {
                    if (std.mem.eql(u8, name, field.name)) {
                        fields.append(arena, field) catch return error.OutOfMemory;
                        break;
                    }
                }
            }

            var made = def;

            made.fields = fields.items;

            return made;
        }

        /// The page's rows by record: they come grouped, so each record's are one slice of
        /// the rows read, taken where they lie.
        fn group(
            ctx: *Ctx,
            many: store.document_values.Many,
        ) Error!std.StringHashMapUnmanaged([]const model.document.Row) {
            std.debug.assert(many.records.len == many.rows.len);
            std.debug.assert(many.rows.len < 1 << 24);

            var map: std.StringHashMapUnmanaged([]const model.document.Row) = .empty;
            var start: u32 = 0;

            for (many.records, 0..) |record, index| {
                const last = index + 1 == many.records.len or
                    !std.mem.eql(u8, many.records[index + 1], record);

                if (last) {
                    const end: u32 = @intCast(index + 1);

                    map.put(ctx.arena, record, many.rows[start..end]) catch {
                        return error.OutOfMemory;
                    };
                    start = end;
                }
            }

            return map;
        }
    };
}

test "listed documents: read with their page, the same as one read each, in list order" {
    const records = @import("../record.zig");
    const content_types = @import("../content_type.zig");
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try registry.SDK.bootstrap(&system);

    _ = try registry.SDK.dispatch(&system, content_types.Create, .{
        .definition = try model.content_type.read(
            system.arena,
            "{\"handle\":\"note\",\"name\":\"Note\",\"fields\":[" ++
                "{\"name\":\"title\",\"label\":\"Title\",\"kind\":\"string\"," ++
                "\"validation\":{\"required\":true}}," ++
                "{\"name\":\"tags\",\"label\":\"Tags\",\"kind\":\"string\",\"many\":true}]}",
        ),
    });
    _ = try registry.SDK.dispatch(&system, content_types.Create, .{
        .definition = try model.content_type.read(
            system.arena,
            "{\"handle\":\"memo\",\"name\":\"Memo\",\"fields\":[" ++
                "{\"name\":\"title\",\"label\":\"Title\",\"kind\":\"string\"," ++
                "\"validation\":{\"required\":true}}]}",
        ),
    });

    const first = try registry.SDK.dispatch(&system, records.Create, .{
        .type = "note",
        .document = .example_of("{\"title\":\"First\",\"tags\":[\"a\",\"b\"]}"),
    });
    _ = try registry.SDK.dispatch(&system, records.Create, .{
        .type = "memo",
        .document = .example_of("{\"title\":\"Second\"}"),
    });
    _ = try registry.SDK.dispatch(&system, records.Create, .{
        .type = "note",
        .document = .example_of("{\"title\":\"Empty\"}"),
    });

    const listed = try registry.SDK.dispatch(&system, records.List, .{
        .types = &.{ "note", "memo" },
        .order = .created_desc,
        .documents = true,
    });

    try std.testing.expectEqual(listed.records.len, listed.documents.len);
    try std.testing.expectEqual(@as(usize, 3), listed.records.len);

    for (listed.records, listed.documents) |record, text| {
        const one = try registry.SDK.dispatch(&system, records.Get, .{
            .id = record.id,
        });

        try std.testing.expectEqualStrings(
            try one.document.to_text(std.heap.page_allocator),
            try text.to_text(std.heap.page_allocator),
        );
    }

    const plain = try registry.SDK.dispatch(&system, records.List, .{
        .type = "note",
    });
    try std.testing.expectEqual(@as(usize, 0), plain.documents.len);
    try std.testing.expect(first.id.len > 0);
}
