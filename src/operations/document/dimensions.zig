//! Reading documents in a combination of the site's dimensions (a language, a variation):
//! each field varying by them gives the combination's value, or its fallback's, under its
//! plain name, and the listed title and slug follow. Whole documents, every combination
//! beside its field, are what the admin and the API read unless they ask for one.

const std = @import("std");
const sdk = @import("../../sdk.zig");
const model = @import("../../model.zig");
const store = @import("../../store.zig");
const site_dimensions = @import("../dimensions.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const Record = store.documents.Record;
const Value = std.json.Value;
const dimension = model.dimension;
const Pair = dimension.Pair;
const Types = @import("listed.zig").Types;

pub fn Of(comptime Domain: type) type {
    return struct {
        const definitions = Domain.definition;

        /// The combination a read is in, highest priority first: the one asked for (each a
        /// dimension of the site's, an empty code its main value); else, for a page drawn for
        /// a visitor or a preview, the request's. Null reads whole documents.
        pub fn wanted_of(ctx: *const Ctx, asked: sdk.Dimensions) Error!?[]const Pair {
            std.debug.assert(ctx.dimensions.len <= dimension.dimensions_max);
            std.debug.assert(!(ctx.delivery and ctx.preview));

            if (asked.pairs.len > 0) {
                return try ordered(ctx, asked.pairs);
            }

            if (ctx.delivery or ctx.preview) {
                return ctx.dimensions;
            }

            return null;
        }

        /// `pairs` checked against the site's dimensions, each named by its own name or its
        /// read option's, and put in their priority order under their own names.
        fn ordered(ctx: *const Ctx, pairs: []const Pair) Error![]const Pair {
            std.debug.assert(pairs.len > 0);

            if (pairs.len > dimension.dimensions_max) {
                return error.Invalid;
            }

            const every = site_dimensions.all(ctx);
            const named = ctx.arena.alloc(Pair, pairs.len) catch return error.OutOfMemory;
            var out: std.ArrayList(Pair) = .empty;

            for (pairs, named) |pair, *one| {
                const known = site_dimensions.read_by(ctx, pair.dimension) orelse {
                    return error.Invalid;
                };

                if (pair.code.len > 0 and !dimension.valid_code(pair.code)) {
                    return error.Invalid;
                }

                one.* = .{
                    .dimension = known.name,
                    .code = pair.code,
                };
            }

            for (every) |declared| {
                for (named) |pair| {
                    if (std.mem.eql(u8, pair.dimension, declared.name)) {
                        out.append(ctx.arena, pair) catch return error.OutOfMemory;
                    }
                }
            }

            if (out.items.len != pairs.len) {
                return error.Invalid;
            }

            return out.items;
        }

        /// The code the dimension with pages of its own is at in `wanted`; empty for its main.
        pub fn addressed_code(ctx: *const Ctx, wanted: []const Pair) []const u8 {
            std.debug.assert(wanted.len <= dimension.dimensions_max);

            const addressed = site_dimensions.addressed(ctx) orelse return "";

            for (wanted) |pair| {
                if (std.mem.eql(u8, pair.dimension, addressed.name)) {
                    return pair.code;
                }
            }

            return "";
        }

        /// The listed documents read in `wanted`, each record's title and slug from its own,
        /// each in what its record puts live of it (`read_as`): worked on in place, never
        /// written out and read again. `types` holds the page's types the read found.
        pub fn resolve_values(
            ctx: *Ctx,
            records: []Record,
            documents: []Value,
            wanted: []const Pair,
            types: *Types,
        ) Error!void {
            std.debug.assert(records.len == documents.len);
            std.debug.assert(wanted.len <= dimension.dimensions_max);

            var out: [dimension.dimensions_max]Pair = undefined;

            for (records, documents) |*record, *document| {
                const def = types.known(record.type_id) orelse blk: {
                    const row = try definitions.find(ctx, record.type_id) orelse continue;

                    types.keep(record.type_id, row.def);

                    break :blk row.def;
                };
                const read = read_as(ctx, record.*, wanted, &out) orelse wanted;

                document.* = try dimension.resolve.resolve(ctx.arena, def.fields, document.*, read);
                retitle(def, record, document.*);
            }
        }

        /// The combination `record` is read in for `wanted`: what it puts live of it
        /// (`model/dimension/live.zig`), in a preview what it will once published; null when
        /// it holds itself back at `wanted`'s address.
        pub fn read_as(
            ctx: *const Ctx,
            record: Record,
            wanted: []const Pair,
            out: *[dimension.dimensions_max]Pair,
        ) ?[]const Pair {
            std.debug.assert(wanted.len <= dimension.dimensions_max);
            std.debug.assert(record.held_back.len <= dimension.live.held_back_len_max);

            const addressed = if (site_dimensions.addressed(ctx)) |found| found.name else "";

            const parked = if (ctx.preview) record.pending_held_back else null;

            return dimension.live.read_as(parked orelse record.held_back, wanted, addressed, out);
        }

        /// The listed records that show in `wanted`, and their documents, in order: on the
        /// site, the ones not held back at its address.
        pub fn kept_in(
            ctx: *Ctx,
            records: []const Record,
            documents: []const Value,
            wanted: []const Pair,
        ) Error!Kept {
            std.debug.assert(records.len == documents.len);
            std.debug.assert(wanted.len <= dimension.dimensions_max);

            var kept_records: std.ArrayList(Record) = .empty;
            var kept_documents: std.ArrayList(Value) = .empty;
            // Only the site leaves held back records out: the admin lists every one.
            const for_site = ctx.delivery or ctx.preview;
            var out: [dimension.dimensions_max]Pair = undefined;

            if (!for_site) {
                return .{
                    .records = ctx.arena.dupe(Record, records) catch return error.OutOfMemory,
                    .documents = ctx.arena.dupe(Value, documents) catch return error.OutOfMemory,
                };
            }

            for (records, documents) |record, document| {
                if (read_as(ctx, record, wanted, &out) != null) {
                    kept_records.append(ctx.arena, record) catch return error.OutOfMemory;
                    kept_documents.append(ctx.arena, document) catch return error.OutOfMemory;
                }
            }

            return .{
                .records = kept_records.items,
                .documents = kept_documents.items,
            };
        }

        pub const Kept = struct {
            records: []Record,
            documents: []Value,
        };

        /// One record's document read in `wanted`, its title and slug from it; not found
        /// where it holds itself back. Read once, written once.
        pub fn resolve_one(
            ctx: *Ctx,
            record: *Record,
            text: *[]const u8,
            wanted: []const Pair,
        ) Error!void {
            std.debug.assert(record.type_id.len > 0);
            std.debug.assert(wanted.len <= dimension.dimensions_max);

            const row = try definitions.find(ctx, record.type_id) orelse return error.NotFound;
            var out: [dimension.dimensions_max]Pair = undefined;
            const read = read_as(ctx, record.*, wanted, &out) orelse return error.NotFound;
            const json = @import("../../lib/json.zig");
            const parsed = json.parse(Value, ctx.arena, text.*, .{}) catch |err| {
                return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
            };
            const resolved = try dimension.resolve.resolve(ctx.arena, row.def.fields, parsed, read);

            retitle(row.def, record, resolved);
            text.* = std.json.Stringify.valueAlloc(ctx.arena, resolved, .{}) catch {
                return error.OutOfMemory;
            };
        }

        /// The record's title and slug as its resolved document has them.
        fn retitle(def: model.content_type.Def, record: *Record, document: Value) void {
            std.debug.assert(record.id.len > 0);
            std.debug.assert(def.handle.len > 0);

            record.title = model.document.title_of(def, document) catch record.title;
            record.slug = model.document.slug_of(def, document) orelse record.slug;
        }
    };
}
