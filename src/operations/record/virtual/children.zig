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

/// A child as its parent shows it (`object_of`), made once as it is read.
const Child = struct {
    object: Value,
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

/// The children of every parent, as the caller may read them, until each parent has the
/// ones it shows: never one list per parent, but one for a group of them, as many parents
/// as fill about one statement with the children the last group had (each child read once,
/// never skipped past again a page later). Each page is read in a scratch and given back
/// once its children are copied out.
pub fn read_children(
    ctx: *Ctx,
    def: model.field.Def,
    parents: []Parent,
    clauses: []const []const u8,
    reads: ?*Reads,
) Error!void {
    std.debug.assert(parents.len > 0 and parents.len <= records.list_max);

    const arena = ctx.arena;
    const ids = try arena.alloc([]const u8, parents.len);

    for (parents, ids) |parent, *id| {
        id.* = parent.id;
    }

    const child_type = def.options.to[0];
    // A type a hook on `record.list` hears is read through the operation itself, a page
    // at a time, so the hook runs as for any list.
    const hooked = registry.SDK.hooked(ctx, records.List, child_type);
    const page_size: u32 = if (hooked) children_page else records.list_max;
    const in: records.List.In = .{
        .type = child_type,
        .filter_field = def.options.via,
        .filter_values = ids,
        .filters = clauses,
        .order = .created_asc,
        .limit = page_size,
        .documents = true,
        .expand = false,
    };
    var reading: Reading = .{
        .ctx = ctx,
        .def = def,
        .in = in,
        .page_size = page_size,
    };
    var own_granted: sdk.Grant = undefined;
    var own_prepared: records.ListRead = undefined;
    var own_made = false;
    defer if (own_made) own_prepared.release();
    var held: ?*Held = null;

    // Otherwise the children come through `record.list` as the caller may read them:
    // asked once, worked out once (once a reader's every page with `reads`), each page
    // then read under that grant as values.
    if (!hooked and reads != null) {
        held = try reads.?.held_for(ctx, in) orelse return;
        reading.granted = &held.?.granted;
        reading.prepared = &held.?.prepared;
    } else if (!hooked) {
        own_granted = registry.SDK.admitted(ctx, records.List, in) catch |err| switch (err) {
            // A type the reader cannot read, or no longer there, has no children to show.
            error.NotFound, error.Denied => return,
            else => return err,
        };
        own_prepared = records.list_read(ctx, in, &own_granted) catch |err| switch (err) {
            error.NotFound, error.Denied => return,
            else => return err,
        };
        own_made = true;
        reading.granted = &own_granted;
        reading.prepared = &own_prepared;
    }

    // A hooked list is asked for every parent at once, as before; a prepared one a group
    // at a time, the first as many parents as the last page's groups had, else as many as
    // a hooked page reads.
    const learned: u32 = if (held) |known| known.each else 0;
    const first: u32 = if (learned > 0) @max(1, page_size * 3 / 4 / learned) else children_page;
    const count: u32 = @intCast(parents.len);
    var group_len: u32 = if (hooked) count else @min(count, first);
    var start: u32 = 0;

    while (start < parents.len) {
        const end: u32 = @intCast(@min(parents.len, start + group_len));
        const read = try reading.group(parents[start..end], ids[start..end]) orelse return;
        // Children a parent of this group had, rounded up: the next group as many parents
        // as fill three quarters of a page with that many each.
        const each = @max(1, (read + (end - start) - 1) / (end - start));

        start = end;
        group_len = @max(1, page_size * 3 / 4 / each);

        if (held) |known| {
            known.each = each;
        }
    }
}

/// One read of children, its pages asked for a group of parents after another.
const Reading = struct {
    ctx: *Ctx,
    def: model.field.Def,
    in: records.List.In,
    page_size: u32,
    granted: *const sdk.Grant = undefined,
    prepared: ?*const records.ListRead = null,

    /// The children of `parents` (whose ids are `ids`) until each has the ones it shows;
    /// answers how many were read, or null when the reader may read none.
    fn group(
        reading: *Reading,
        parents: []Parent,
        ids: []const []const u8,
    ) Error!?u32 {
        std.debug.assert(parents.len == ids.len);
        std.debug.assert(parents.len > 0);

        const ctx = reading.ctx;
        const arena = ctx.arena;
        const own = try ctx.scratch();
        // Inside a caller's loop that works in the scratch (a query's page), the pages are
        // read in the calls' scratch, so each is given back once its children are copied out.
        const scratch = if (own.holds(arena)) try ctx.call_scratch() else own;
        // Both in use by the caller: the pages are kept until its own rewind.
        const nested = scratch.holds(arena);
        var in = reading.in;
        var offset: u32 = 0;
        var read: u32 = 0;

        in.filter_values = ids;

        while (!all_settled(parents)) {
            const begun = scratch.mark();
            defer if (!nested) scratch.rewind(begun);

            var paged = ctx.*;

            paged.arena = scratch.allocator();

            const page = if (reading.prepared) |once|
                records.list_page(&paged, once, reading.granted, .{
                    .among = ids,
                    .offset = offset,
                    .limit = reading.page_size,
                }, null)
            else
                dispatched(&paged, in, offset);
            const listed = page catch |err| switch (err) {
                error.NotFound, error.Denied => return null,
                else => return err,
            };

            read += @intCast(listed.records.len);

            for (listed.records, listed.documents) |record, document| {
                try take_child(arena, reading.def, parents, record, document);
            }

            if (listed.records.len < reading.page_size) {
                break;
            }

            offset += reading.page_size;
        }

        return read;
    }
};

/// The children reads of a reader going through many pages (a query): each field's read
/// asked and worked out once, in memory that outlasts the pages, not again every page.
pub const Reads = struct {
    memory: std.mem.Allocator,
    held: std.ArrayList(*Held) = .empty,

    /// Every kept read's statements finalized: once the reader is done with its pages.
    pub fn release(reads: *const Reads) void {
        std.debug.assert(reads.held.items.len <= 64 << 10);

        for (reads.held.items) |known| {
            if (!known.none) {
                known.prepared.release();
            }
        }
    }

    /// The read `in` asks for, worked out the first time; null when the reader may read
    /// none of it. `in` is kept in `memory`: the caller's may be given back with its page.
    fn held_for(reads: *Reads, ctx: *Ctx, in: records.List.In) Error!?*Held {
        std.debug.assert(in.type != null);
        std.debug.assert(in.filter_field != null);
        std.debug.assert(in.filter_values.len > 0);

        const via = in.filter_field.?;

        for (reads.held.items) |known| {
            const same = std.mem.eql(u8, known.in.type.?, in.type.?) and
                std.mem.eql(u8, known.in.filter_field.?, via) and
                same_texts(known.in.filters, in.filters);

            if (same) {
                return if (known.none) null else known;
            }
        }

        const memory = reads.memory;
        const made = try memory.create(Held);
        var kept = in;

        kept.type = try memory.dupe(u8, in.type.?);
        kept.filter_field = try memory.dupe(u8, via);
        kept.filters = try dupe_texts(memory, in.filters);
        kept.filter_values = try dupe_texts(memory, in.filter_values);
        made.* = .{
            .in = kept,
        };
        reads.held.append(memory, made) catch return error.OutOfMemory;

        // Worked out in the lasting memory, as the reader's own.
        var lasting = ctx.*;

        lasting.arena = memory;
        defer ctx.next_operation_id = lasting.next_operation_id;

        made.granted = registry.SDK.admitted(&lasting, records.List, kept) catch |err| {
            return refused(made, err);
        };
        made.prepared = records.list_read(&lasting, kept, &made.granted) catch |err| {
            return refused(made, err);
        };

        return made;
    }
};

/// One field's children read, as `Reads` keeps it.
const Held = struct {
    in: records.List.In,
    granted: sdk.Grant = undefined,
    prepared: records.ListRead = undefined,
    /// The reader may read none of it (a type it cannot read, or no longer there).
    none: bool = false,
    /// Children a parent had in the last group read: the next page's first group fits it.
    each: u32 = 0,
};

/// A read the reader may not make kept as none; any other error passed on.
fn refused(made: *Held, err: Error) Error!?*Held {
    std.debug.assert(!made.none);

    switch (err) {
        error.NotFound, error.Denied => {
            made.none = true;

            return null;
        },
        else => return err,
    }
}

fn same_texts(known: []const []const u8, asked: []const []const u8) bool {
    std.debug.assert(known.len <= 64 << 10);

    if (known.len != asked.len) {
        return false;
    }

    for (known, asked) |left, right| {
        if (!std.mem.eql(u8, left, right)) {
            return false;
        }
    }

    return true;
}

fn dupe_texts(memory: std.mem.Allocator, texts: []const []const u8) Error![]const []const u8 {
    std.debug.assert(texts.len <= 64 << 10);

    const copies = try memory.alloc([]const u8, texts.len);

    for (texts, copies) |text, *copy| {
        copy.* = try memory.dupe(u8, text);
    }

    return copies;
}

/// A page of children through `record.list` itself, its documents read into values in
/// the page's memory.
fn dispatched(paged: *Ctx, in: records.List.In, offset: u32) Error!records.ListValues {
    std.debug.assert(in.limit > 0);

    var asked = in;

    asked.offset = offset;

    const listed = try registry.SDK.dispatch(paged, records.List, asked);
    const documents = try paged.arena.alloc(Value, listed.documents.len);

    for (listed.documents, documents) |given, *document| {
        document.* = given.tree(paged.arena) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
        };
    }

    return .{
        .records = listed.records,
        .documents = documents,
    };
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
    document: Value,
) Error!void {
    std.debug.assert(record.id.len > 0);

    if (document != .object) {
        return;
    }

    const named = reference_in(document.object.get(def.options.via)) orelse return;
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
        // Read in a page given back next: copied out whole.
        .object = try object_of(arena, record, document),
    };

    if (at) |index| {
        parent.kept_found[index] = child;
        parent.kept_left -= 1;
    } else {
        parent.rest.append(arena, child) catch return error.OutOfMemory;
    }
}

/// `value` copied into `arena`, every string and container with it.
fn copied(arena: std.mem.Allocator, value: Value) Error!Value {
    std.debug.assert(value != .number_string or value.number_string.len > 0);

    return switch (value) {
        .null, .bool, .integer, .float => value,
        .number_string => |text| .{
            .number_string = try arena.dupe(u8, text),
        },
        .string => |text| .{
            .string = try arena.dupe(u8, text),
        },
        .array => |array| blk: {
            var items = std.json.Array.init(arena);

            items.ensureTotalCapacityPrecise(array.items.len) catch return error.OutOfMemory;

            for (array.items) |item| {
                items.appendAssumeCapacity(try copied(arena, item));
            }

            break :blk .{
                .array = items,
            };
        },
        .object => |object| blk: {
            var made: std.json.ObjectMap = .empty;

            made.ensureTotalCapacity(arena, object.count()) catch return error.OutOfMemory;

            for (object.keys(), object.values()) |key, held| {
                made.putAssumeCapacity(try arena.dupe(u8, key), try copied(arena, held));
            }

            break :blk .{
                .object = made,
            };
        },
    };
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
    const shown = @min(children_max, parent.kept.len + parent.rest.items.len);

    items.ensureTotalCapacityPrecise(shown) catch return error.OutOfMemory;

    for (parent.kept_found) |found| {
        if (found) |child| {
            items.appendAssumeCapacity(child.object);
        }
    }

    for (parent.rest.items) |child| {
        if (items.items.len == children_max) {
            break;
        }

        items.appendAssumeCapacity(child.object);
    }

    parent.document.object.put(arena, def.name, .{
        .array = items,
    }) catch return error.OutOfMemory;
}

/// A child as its parent shows it: `_id`, `_type`, then its fields, every one copied into
/// `arena` (the page it was read in is given back).
fn object_of(arena: std.mem.Allocator, record: Record, document: Value) Error!Value {
    std.debug.assert(record.id.len > 0);
    std.debug.assert(document == .object);

    var object: std.json.ObjectMap = .empty;

    object.ensureTotalCapacity(arena, document.object.count() + 2) catch {
        return error.OutOfMemory;
    };
    object.putAssumeCapacity("_id", .{
        .string = try arena.dupe(u8, record.id),
    });
    object.putAssumeCapacity("_type", .{
        .string = try arena.dupe(u8, record.type),
    });

    for (document.object.keys(), document.object.values()) |key, held| {
        object.putAssumeCapacity(try arena.dupe(u8, key), try copied(arena, held));
    }

    return .{
        .object = object,
    };
}
