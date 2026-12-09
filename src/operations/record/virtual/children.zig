//! A virtual field's children for a page of records: read together, as the caller may read
//! them, and placed in each parent's document.

const std = @import("std");
const sdk = @import("../../../sdk.zig");
const registry = @import("../../../server/registry.zig");
const model = @import("../../../model.zig");
const records = @import("../../record.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const Record = records.Record;
const Value = std.json.Value;
const children_max = @import("../virtual.zig").children_max;

/// Children read a page at a time while the ones the records show are looked for: as many
/// as a query reads at once, so a page with its working copies fits the scratch.
const children_page: u32 = 20;

const Child = struct {
    id: []const u8,
    type: []const u8,
    fields: Value,
};

/// A record whose virtual field is worked out: its document, the ids the field keeps in
/// order, and the children found for it so far.
pub const Parent = struct {
    id: []const u8,
    document: *Value,
    kept: []const []const u8,
    kept_found: []?Child,
    kept_left: u32,
    rest: std.ArrayList(Child) = .empty,

    /// Every kept child found and the rest full: nothing more is read for it.
    fn settled(parent: *const Parent) bool {
        std.debug.assert(parent.kept_left <= parent.kept.len);

        return parent.kept_left == 0 and parent.rest.items.len >= children_max - parent.kept.len;
    }
};

/// The record's document with the ids its field keeps; null when it is no object.
pub fn parent_of(
    arena: std.mem.Allocator,
    def: model.field.Def,
    id: []const u8,
    document: *Value,
) Error!?Parent {
    std.debug.assert(id.len > 0);
    std.debug.assert(def.options.via.len > 0);

    if (document.* != .object) {
        return null;
    }

    var kept: std.ArrayList([]const u8) = .empty;

    if (document.object.get(def.name)) |held| {
        if (held == .array) {
            for (held.array.items) |item| {
                if (kept.items.len == children_max) {
                    break;
                }

                const fresh = item == .string and item.string.len > 0 and
                    index_of(kept.items, item.string) == null;

                if (fresh) {
                    kept.append(arena, item.string) catch return error.OutOfMemory;
                }
            }
        }
    }

    const kept_found = try arena.alloc(?Child, kept.items.len);

    @memset(kept_found, null);

    return .{
        .id = id,
        .document = document,
        .kept = kept.items,
        .kept_found = kept_found,
        .kept_left = @intCast(kept.items.len),
    };
}

/// The children of every parent, as the caller may read them, a page at a time until each
/// parent has the ones it shows: one list for all of them, never one per parent. Each page
/// is read in a scratch and given back once its children are copied out.
pub fn read_children(
    ctx: *Ctx,
    def: model.field.Def,
    parents: []Parent,
    clauses: []const []const u8,
) Error!void {
    std.debug.assert(parents.len > 0 and parents.len <= records.list_max);

    const arena = ctx.arena;
    const ids = try arena.alloc([]const u8, parents.len);

    for (parents, ids) |parent, *id| {
        id.* = parent.id;
    }

    const own = try ctx.scratch();
    // Inside a caller's loop that works in the scratch (a query's page), the pages are read
    // in the calls' scratch, so each is given back once its children are copied out.
    const scratch = if (own.holds(arena)) try ctx.call_scratch() else own;
    // Both in use by the caller: the pages are kept until its own rewind.
    const nested = scratch.holds(arena);
    var offset: u32 = 0;

    while (!all_settled(parents)) {
        const begun = scratch.mark();
        defer if (!nested) scratch.rewind(begun);

        var paged = ctx.*;

        paged.arena = scratch.allocator();

        const listed = registry.SDK.dispatch(&paged, records.List, .{
            .type = def.options.to[0],
            .filter_field = def.options.via,
            .filter_values = ids,
            .filters = clauses,
            .order = .created_asc,
            .limit = children_page,
            .offset = offset,
            .documents = true,
            .expand = false,
        }) catch |err| switch (err) {
            // A type the reader cannot read, or no longer there, has no children to show.
            error.NotFound, error.Denied => return,
            else => return err,
        };

        for (listed.records, listed.documents) |record, text| {
            try take_child(arena, def, parents, record, text.text);
        }

        if (listed.records.len < children_page) {
            return;
        }

        offset += children_page;
    }
}

fn all_settled(parents: []const Parent) bool {
    std.debug.assert(parents.len > 0);

    for (parents) |*parent| {
        if (!parent.settled()) {
            return false;
        }
    }

    return true;
}

/// A child read for the page, kept by the parent its reference names when that parent
/// still shows it.
fn take_child(
    arena: std.mem.Allocator,
    def: model.field.Def,
    parents: []Parent,
    record: Record,
    text: []const u8,
) Error!void {
    std.debug.assert(record.id.len > 0);
    std.debug.assert(text.len > 0);

    const fields = std.json.parseFromSliceLeaky(Value, arena, text, .{
        .allocate = .alloc_always,
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else {};

    if (fields != .object) {
        return;
    }

    const named = reference_in(fields.object.get(def.options.via)) orelse return;
    const parent = parent_named(parents, named) orelse return;
    const at = index_of(parent.kept, record.id);
    const wanted = if (at) |index|
        parent.kept_found[index] == null
    else
        parent.rest.items.len < children_max - parent.kept.len;

    if (!wanted) {
        return;
    }

    const child: Child = .{
        .id = try arena.dupe(u8, record.id),
        .type = try arena.dupe(u8, record.type),
        .fields = fields,
    };

    if (at) |index| {
        parent.kept_found[index] = child;
        parent.kept_left -= 1;
    } else {
        parent.rest.append(arena, child) catch return error.OutOfMemory;
    }
}

/// The id a reference field holds: an id, or an object naming one.
fn reference_in(held: ?Value) ?[]const u8 {
    const value = held orelse return null;

    std.debug.assert(value != .number_string or value.number_string.len > 0);

    return switch (value) {
        .string => |id| if (id.len > 0) id else null,
        .object => |object| blk: {
            const id = object.get("_ref") orelse object.get("_id") orelse break :blk null;

            break :blk if (id == .string and id.string.len > 0) id.string else null;
        },
        else => null,
    };
}

fn parent_named(parents: []Parent, id: []const u8) ?*Parent {
    std.debug.assert(id.len > 0);

    for (parents) |*parent| {
        if (std.mem.eql(u8, parent.id, id)) {
            return parent;
        }
    }

    return null;
}

fn index_of(ids: []const []const u8, id: []const u8) ?u32 {
    std.debug.assert(id.len > 0);
    std.debug.assert(ids.len <= children_max);

    for (ids, 0..) |known, index| {
        if (std.mem.eql(u8, known, id)) {
            return @intCast(index);
        }
    }

    return null;
}

/// The parent's document with the field's kept ids replaced by its children: the kept order
/// first, the rest after in the order they were made, `children_max` in all.
pub fn place(arena: std.mem.Allocator, def: model.field.Def, parent: *Parent) Error!void {
    std.debug.assert(parent.document.* == .object);
    std.debug.assert(parent.kept_found.len == parent.kept.len);

    var items = std.json.Array.init(arena);

    for (parent.kept_found) |found| {
        if (found) |child| {
            items.append(try object_of(arena, child)) catch return error.OutOfMemory;
        }
    }

    for (parent.rest.items) |child| {
        if (items.items.len == children_max) {
            break;
        }

        items.append(try object_of(arena, child)) catch return error.OutOfMemory;
    }

    parent.document.object.put(arena, def.name, .{
        .array = items,
    }) catch return error.OutOfMemory;
}

/// A child as its parent shows it: `_id`, `_type`, then its fields.
fn object_of(arena: std.mem.Allocator, child: Child) Error!Value {
    std.debug.assert(child.id.len > 0);

    var object: std.json.ObjectMap = .empty;

    object.put(arena, "_id", .{
        .string = child.id,
    }) catch return error.OutOfMemory;
    object.put(arena, "_type", .{
        .string = child.type,
    }) catch return error.OutOfMemory;

    if (child.fields == .object) {
        var entries = child.fields.object.iterator();

        while (entries.next()) |entry| {
            object.put(arena, entry.key_ptr.*, entry.value_ptr.*) catch return error.OutOfMemory;
        }
    }

    return .{
        .object = object,
    };
}
