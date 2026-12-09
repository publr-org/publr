//! Virtual fields, worked out when records are read (`record list` with documents, `record
//! get` for delivery): `referenced_by` puts in place of the ids it keeps the records of its
//! type whose reference points here, in the kept order, the ones not yet ordered after in
//! the order they were made. One list for a whole page of records, read as the caller with
//! the parent read's status and owner clauses; one level deep.

const std = @import("std");
const sdk = @import("../../sdk.zig");
const model = @import("../../model.zig");
const records = @import("../record.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const Record = records.Record;
const Value = std.json.Value;
const Types = @import("../document/listed.zig").Types;
const children = @import("virtual/children.zig");

/// The children a virtual field holds for one record, at most: the ones its kept order
/// names first, then the rest in the order they were made. More are read with a query of
/// the children's type.
pub const children_max: u32 = 50;

pub const Expanding = struct {
    /// The parent read's status and owner filters (`status:is:published`,
    /// `created:by:<id>`), kept for the children so they read as their parents did.
    clauses: []const []const u8 = &.{},
    /// The page's types the read found.
    types: *Types,
    /// Only the virtual fields named here; empty works out every one.
    only: []const []const u8 = &.{},
};

/// Each document's virtual fields worked out, in place.
pub fn expand(
    ctx: *Ctx,
    found: []const Record,
    documents: []Value,
    expanding: Expanding,
) Error!void {
    const types = expanding.types;
    const clauses = expanding.clauses;

    std.debug.assert(found.len == documents.len);
    std.debug.assert(found.len <= records.list_max);

    var done: std.StringHashMapUnmanaged(void) = .empty;

    for (found) |record| {
        if (done.contains(record.type)) {
            continue;
        }

        done.put(ctx.arena, record.type, {}) catch return error.OutOfMemory;

        const def = types.known(record.type_id) orelse blk: {
            const row = try records.domain.definition.find(ctx, record.type) orelse continue;

            types.keep(record.type_id, row.def);

            break :blk row.def;
        };

        for (def.fields) |field| {
            const named = expanding.only.len == 0 or named_in(expanding.only, field.name);

            if (model.field.is_virtual(field.kind) and field.options.to.len == 1 and named) {
                try expand_field(ctx, record.type, field, found, documents, clauses);
            }
        }
    }
}

/// One record's document, as JSON text, with its virtual fields worked out.
pub fn expand_one(ctx: *Ctx, record: Record, text: []const u8) Error![]const u8 {
    std.debug.assert(text.len > 0);
    std.debug.assert(record.id.len > 0);

    const json = @import("../../lib/json.zig");
    var documents = [_]Value{json.parse(Value, ctx.arena, text, .{}) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else text;
    }};
    var types: Types = .{};

    try expand(ctx, &.{record}, &documents, .{
        .types = &types,
    });

    return std.json.Stringify.valueAlloc(ctx.arena, documents[0], .{}) catch {
        return error.OutOfMemory;
    };
}

/// One virtual field over the page's records of one type: each parent's document read once,
/// the children of every parent read together, each placed in its parent's document.
fn expand_field(
    ctx: *Ctx,
    type_handle: []const u8,
    def: model.field.Def,
    found: []const Record,
    documents: []Value,
    clauses: []const []const u8,
) Error!void {
    std.debug.assert(model.field.is_virtual(def.kind));
    std.debug.assert(type_handle.len > 0);

    var parents: std.ArrayList(children.Parent) = .empty;

    for (found, documents) |record, *document| {
        if (!std.mem.eql(u8, record.type, type_handle)) {
            continue;
        }

        const parent = try children.parent_of(ctx.arena, def, record.id, document) orelse continue;

        parents.append(ctx.arena, parent) catch return error.OutOfMemory;
    }

    if (parents.items.len == 0) {
        return;
    }

    try children.read_children(ctx, def, parents.items, clauses);

    for (parents.items) |*parent| {
        try children.place(ctx.arena, def, parent);
    }
}

fn named_in(names: []const []const u8, name: []const u8) bool {
    std.debug.assert(name.len > 0);

    for (names) |each| {
        if (std.mem.eql(u8, each, name)) {
            return true;
        }
    }

    return false;
}

/// The clauses of a list a virtual field's children keep: its statuses and owner.
pub fn kept_clauses(
    arena: std.mem.Allocator,
    filters: []const []const u8,
) Error![]const []const u8 {
    std.debug.assert(filters.len <= 64 << 10);

    var kept: std.ArrayList([]const u8) = .empty;

    for (filters) |clause| {
        const status = std.mem.startsWith(u8, clause, "status:");
        const owner = std.mem.startsWith(u8, clause, "created:by:");

        if (status or owner) {
            kept.append(arena, clause) catch return error.OutOfMemory;
        }
    }

    return kept.items;
}
