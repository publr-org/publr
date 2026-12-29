//! A unit's rows, read through core's `project.get` exactly as `project.put` takes them back:
//! each table's rows the JSON objects core keeps them as, ordered by their text. A content
//! type and a taxonomy are kept here by handle; core knows them by id.
const std = @import("std");
const publr = @import("../../publr/root.zig");
const reach = @import("reach.zig");
const Kind = @import("units.zig").Kind;

const Ctx = publr.Ctx;
const Get = publr.operations.project.Get;
const Listed = @typeInfo(@FieldType(Get.Out, "every")).pointer.child;
/// Units one `project.get` reads the rows of, at most.
pub const ids_max: u32 = Get.In.bulk_limits.ids;
const keys_max: u32 = 1_000_000;

pub const Table = struct {
    name: []const u8,
    /// The unit's own row, updated in place; the others are replaced whole.
    parent: bool = false,
    /// Made from the unit's other rows when it lands (search text): never read, never a
    /// conflict. States kept before `project.get` read rows hold it.
    derived: bool = false,
    /// One row at most, compared column by column (`media.filename`): a file's facts.
    columns: bool = false,
};

/// Where a record's file in the media library is: its `media` row, the fifth table.
pub const media_table = 4;

const record_tables = [_]Table{
    .{
        .name = "records",
        .parent = true,
    },
    .{
        .name = "record_values",
    },
    .{
        .name = "record_terms",
    },
    .{
        .name = "record_search",
        .derived = true,
    },
    // Its file, when it is one in the media library: the bytes are named by its key and hash.
    .{
        .name = "media",
        .columns = true,
    },
};
const term_tables = [_]Table{
    .{
        .name = "terms",
        .parent = true,
    },
    .{
        .name = "term_values",
    },
    .{
        .name = "term_search",
        .derived = true,
    },
};
/// A type's fields are a field group owned by its id.
const content_type_tables = [_]Table{
    .{
        .name = "content_types",
        .parent = true,
    },
    .{
        .name = "field_groups",
    },
};
const taxonomy_tables = [_]Table{
    .{
        .name = "taxonomies",
        .parent = true,
    },
    .{
        .name = "field_groups",
    },
};
const field_group_tables = [_]Table{.{
    .name = "field_groups",
    .parent = true,
}};
const plugin_tables = [_]Table{.{
    .name = "sandboxed_plugins",
    .parent = true,
}};

pub fn tables_of(kind: Kind) []const Table {
    const tables: []const Table = switch (kind) {
        .record => &record_tables,
        .term => &term_tables,
        .content_type => &content_type_tables,
        .taxonomy => &taxonomy_tables,
        .field_group => &field_group_tables,
        .plugin => &plugin_tables,
        .app, .file => &.{},
    };

    std.debug.assert(tables.len == 0 or tables[0].parent);
    std.debug.assert(kind != .record or std.mem.eql(u8, tables[media_table].name, "media"));

    return tables;
}

/// Publr itself, whoever the call is for, on whichever copy `ctx` reads.
fn reader(ctx: *Ctx) !*Ctx {
    return reach.as_core(ctx);
}

/// The unit's rows: each table's one JSON array, as `tables_of` lists them (`[]` for none).
pub fn read(
    ctx: *Ctx,
    arena: std.mem.Allocator,
    kind: Kind,
    key: []const u8,
) ![]const []const u8 {
    std.debug.assert(key.len > 0);

    const found = try read_many(ctx, arena, kind, &.{key});

    std.debug.assert(found.len == 1);

    return found[0];
}

/// A record's or a term's rows as core answered them (`{"<table>":[...],...}`), read where
/// the answer lies: for what reads a row or two, with no text between.
pub fn read_tree(ctx: *Ctx, arena: std.mem.Allocator, kind: Kind, id: []const u8) !std.json.Value {
    std.debug.assert(kind == .record or kind == .term);
    std.debug.assert(id.len > 0);

    const got = try (try reader(ctx)).call(Get, .{
        .kind = @tagName(kind),
        .ids = &.{id},
    });

    std.debug.assert(got.units.len == 1);

    return got.units[0].rows.tree(arena);
}

/// Each key's rows, as `read` answers one: one `project.get` for them all.
pub fn read_many(
    ctx: *Ctx,
    arena: std.mem.Allocator,
    kind: Kind,
    keys_given: []const []const u8,
) ![]const []const []const u8 {
    std.debug.assert(keys_given.len <= ids_max);

    const tables = tables_of(kind);
    const found = try arena.alloc([]const []const u8, keys_given.len);

    for (found) |*slot| {
        slot.* = try none(arena, tables);
    }

    if (tables.len == 0) {
        return found;
    }

    const ids = try ids_of(ctx, arena, kind, keys_given);
    var asked: std.ArrayList([]const u8) = .empty;

    for (ids) |id| {
        if (id.len > 0) {
            try asked.append(arena, id);
        }
    }

    if (asked.items.len == 0) {
        return found;
    }

    const got = try (try reader(ctx)).call(Get, .{
        .kind = @tagName(kind),
        .ids = asked.items,
    });
    var next: u32 = 0;

    std.debug.assert(got.units.len == asked.items.len);

    for (ids, found) |id, *slot| {
        if (id.len == 0) {
            continue;
        }

        slot.* = try split(arena, tables, (try got.units[next].rows.to_text(arena)));
        next += 1;
    }

    return found;
}

/// The ids core knows the keys by: a type's and a taxonomy's from their handles (empty for
/// one this copy does not have), the key itself for the rest.
fn ids_of(
    ctx: *Ctx,
    arena: std.mem.Allocator,
    kind: Kind,
    keys_given: []const []const u8,
) ![]const []const u8 {
    if (kind != .content_type and kind != .taxonomy) {
        return keys_given;
    }

    const listed = try every(ctx, arena, kind);
    const ids = try arena.alloc([]const u8, keys_given.len);

    for (keys_given, ids) |handle, *id| {
        id.* = "";

        for (listed) |one| {
            if (std.mem.eql(u8, one.handle, handle)) {
                id.* = one.id;
            }
        }
    }

    return ids;
}

fn none(arena: std.mem.Allocator, tables: []const Table) ![]const []const u8 {
    const found = try arena.alloc([]const u8, tables.len);

    @memset(found, "[]");

    return found;
}

/// Each table's rows in `rows` (`{"<table>":[...],...}`), as the array's own text: what
/// core answered, never written again. A table it does not hold reads as `[]`.
pub fn split(
    arena: std.mem.Allocator,
    tables: []const Table,
    rows: []const u8,
) ![]const []const u8 {
    std.debug.assert(rows.len > 0);

    const found = try arena.alloc([]const u8, tables.len);
    var scanner = std.json.Scanner.initCompleteInput(arena, rows);
    defer scanner.deinit();

    @memset(found, "[]");

    if (try scanner.next() != .object_begin) {
        return error.InvalidState;
    }

    while (true) {
        const token = try scanner.nextAlloc(arena, .alloc_if_needed);
        const name = switch (token) {
            .object_end => break,
            .string, .allocated_string => |text| text,
            else => return error.InvalidState,
        };
        const start = scanner.cursor;

        try scanner.skipValue();

        const value = std.mem.trimStart(u8, rows[start..scanner.cursor], " \t\r\n:");

        for (tables, found) |table, *slot| {
            if (std.mem.eql(u8, table.name, name)) {
                slot.* = value;
            }
        }
    }

    return found;
}

/// Every unit of a kind this copy holds, a page of `project.get` at a time.
fn every(ctx: *Ctx, arena: std.mem.Allocator, kind: Kind) ![]const Listed {
    std.debug.assert(ctx.now().ms >= 0);

    var all: std.ArrayList(Listed) = .empty;
    var after: []const u8 = "";

    while (true) {
        const page = try (try reader(ctx)).call(Get, .{
            .kind = @tagName(kind),
            .every = true,
            .after = after,
        });

        if (all.items.len + page.every.len > keys_max) {
            return error.TooManyUnits;
        }

        try all.appendSlice(arena, page.every);

        if (page.next.len == 0) {
            break;
        }

        after = page.next;
    }

    return all.items;
}

/// The keys of every unit of a kind a copy holds, in order: a type's and a taxonomy's are
/// their handles.
pub fn keys(ctx: *Ctx, arena: std.mem.Allocator, kind: Kind) ![]const []const u8 {
    std.debug.assert(ctx.now().ms >= 0);

    if (tables_of(kind).len == 0) {
        return &.{};
    }

    const by_handle = kind == .content_type or kind == .taxonomy;
    var found: std.ArrayList([]const u8) = .empty;
    var after: []const u8 = "";

    // A page read at a time in its own memory, only the keys kept: a copy's rows are many,
    // and their whole listing is far more than their keys.
    while (true) {
        var step = ctx.scope();
        defer step.end();

        const page = try (try reader(ctx)).call(Get, .{
            .kind = @tagName(kind),
            .every = true,
            .after = after,
        });

        if (found.items.len + page.every.len > keys_max) {
            return error.TooManyUnits;
        }

        try found.ensureUnusedCapacity(arena, page.every.len);

        for (page.every) |one| {
            found.appendAssumeCapacity(try arena.dupe(u8, if (by_handle) one.handle else one.id));
        }

        if (page.next.len == 0) {
            break;
        }

        after = try arena.dupe(u8, page.next);
    }

    if (by_handle) {
        std.mem.sortUnstable([]const u8, found.items, {}, less_than);
    }

    return found.items;
}

fn less_than(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.order(u8, left, right) == .lt;
}

/// The modules an installed plugin's row names: its own, the next and the previous.
pub fn module_hashes(arena: std.mem.Allocator, plugin_rows: []const u8) ![]const []const u8 {
    std.debug.assert(plugin_rows.len > 0);

    const Row = struct {
        hash: ?[]const u8 = null,
        next_hash: ?[]const u8 = null,
        previous_hash: ?[]const u8 = null,
    };
    const parsed = try std.json.parseFromSliceLeaky([]const Row, arena, plugin_rows, .{
        .ignore_unknown_fields = true,
    });
    var found: std.ArrayList([]const u8) = .empty;

    for (parsed) |row| {
        for ([_]?[]const u8{ row.hash, row.next_hash, row.previous_hash }) |hash| {
            if (hash) |found_hash| {
                try found.append(arena, found_hash);
            }
        }
    }

    return found.items;
}

test "a unit's rows split by table as core wrote them, a table not answered as none" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const terms = "[{\"record\":\"r1\",\"term\":\"t1\"},{\"record\":\"r1\",\"term\":\"t2\"}]";
    const own = "[{\"id\":\"r1\",\"title\":\"a],\\\"b\"}]";
    const rows = "{\"records\":" ++ own ++ ",\"record_values\":[]," ++
        "\"record_terms\":" ++ terms ++ "}";
    const found = try split(arena, tables_of(.record), rows);

    try std.testing.expectEqual(@as(usize, 5), found.len);
    try std.testing.expectEqualStrings(own, found[0]);
    try std.testing.expectEqualStrings("[]", found[1]);
    try std.testing.expectEqualStrings(terms, found[2]);
    try std.testing.expectEqualStrings("[]", found[3]);
    try std.testing.expectEqualStrings("[]", found[media_table]);

    const plugin = "[{\"name\":\"shelf\",\"hash\":\"aa\",\"next_hash\":null," ++
        "\"previous_hash\":\"bb\"}]";
    const hashes = try module_hashes(arena, plugin);

    try std.testing.expectEqual(@as(usize, 2), hashes.len);
    try std.testing.expectEqualStrings("bb", hashes[1]);
}
