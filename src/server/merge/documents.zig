//! What a copy says of a record or a term where people read it: its type, status and title,
//! and its type's fields. The document's rows are read through `project.get`, as stored
//! (any status, the trash included); its type's definition through `content_type.get` or
//! `taxonomy.get`. All as Publr itself, on whichever copy `ctx` reads.
const std = @import("std");
const publr = @import("../../publr/root.zig");
const reach = @import("reach.zig");
const rows = @import("rows.zig");
const Kind = @import("units.zig").Kind;

const Ctx = publr.Ctx;
const operations = publr.operations;
pub const Def = @FieldType(operations.content_type.Get.Out, "definition");

/// A record or a term as stored: its type's id, its status, its values' rows.
pub const Document = struct {
    /// Why: the id core's own row holds, read back to ask for its type's definition
    type_id: []const u8,
    status: []const u8,
    /// Its values' rows, as core answered them.
    values: []const std.json.Value,
};

/// The record or term `id`; null when this copy does not have it.
pub fn document(ctx: *Ctx, arena: std.mem.Allocator, kind: Kind, id: []const u8) !?Document {
    std.debug.assert(kind == .record or kind == .term);
    std.debug.assert(id.len > 0);

    const tables = rows.tables_of(kind);
    const found = try rows.read_tree(ctx, arena, kind, id);
    const own = table_rows(found, tables[0].name);

    if (own.len != 1) {
        return null;
    }

    return .{
        .type_id = text_in(own[0], "type_id") orelse return error.InvalidState,
        .status = text_in(own[0], "status") orelse return error.InvalidState,
        .values = table_rows(found, tables[1].name),
    };
}

/// The rows of `table` in a unit's rows by table; none when it holds none.
fn table_rows(found: std.json.Value, table: []const u8) []const std.json.Value {
    std.debug.assert(table.len > 0);

    if (found != .object) {
        return &.{};
    }

    const listed = found.object.get(table) orelse return &.{};

    return if (listed == .array) listed.array.items else &.{};
}

/// A row's column, when it is text.
fn text_in(row: std.json.Value, column: []const u8) ?[]const u8 {
    std.debug.assert(column.len > 0);

    if (row != .object) {
        return null;
    }

    const value = row.object.get(column) orelse return null;

    return if (value == .string) value.string else null;
}

/// The definition of a record's type or a term's taxonomy, by its id; null when this copy
/// does not have it.
pub fn definition(ctx: *Ctx, kind: Kind, type_id: []const u8) !?Def {
    std.debug.assert(kind == .record or kind == .term);
    std.debug.assert(type_id.len > 0);

    const reader = try reach.as_core(ctx);

    if (kind == .record) {
        const got = reader.call(operations.content_type.Get, .{
            .type = type_id,
        }) catch |err| return if (err == error.NotFound) null else err;

        return got.definition;
    }

    const got = reader.call(operations.taxonomy.Get, .{
        .taxonomy = type_id,
    }) catch |err| return if (err == error.NotFound) null else err;

    return got.definition;
}

/// The document's title: its type's title field, live first; null when it has none.
pub fn title_of(found: Document, title_field: []const u8) ?[]const u8 {
    std.debug.assert(found.type_id.len > 0);

    var chosen: ?std.json.Value = null;

    for (found.values) |row| {
        const field = text_in(row, "field") orelse continue;
        const first = switch (row.object.get("ordinal") orelse .null) {
            .integer => |number| number == 0,
            .float => |number| number == 0,
            else => false,
        };

        if (!first or !std.mem.eql(u8, field, title_field)) {
            continue;
        }

        const live = std.mem.eql(u8, text_in(row, "slot") orelse "", "live");

        if (chosen == null or live) {
            chosen = row.object.get("value") orelse .null;
        }
    }

    const title = chosen orelse return null;

    return switch (title) {
        .string => |text| if (text.len == 0) null else text,
        else => null,
    };
}

/// A field of the definition, by name; null when it lacks it.
pub fn field_of(def: Def, name: []const u8) ?@typeInfo(@FieldType(Def, "fields")).pointer.child {
    std.debug.assert(def.fields.len <= 1 << 16);

    if (name.len == 0) {
        return null;
    }

    for (def.fields) |field| {
        if (std.mem.eql(u8, field.name, name)) {
            return field;
        }
    }

    return null;
}

test "a title is the title field's first value, live first, empty as none" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const values = "[{\"record\":\"r1\",\"slot\":\"pending\",\"field\":\"title\",\"ordinal\":0," ++
        "\"value\":\"Draft\"},{\"record\":\"r1\",\"slot\":\"live\",\"field\":\"title\"," ++
        "\"ordinal\":0,\"value\":\"Hello\"},{\"slot\":\"live\",\"field\":\"name\"," ++
        "\"ordinal\":0,\"value\":\"\"}]";
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, values, .{});
    const found: Document = .{
        .type_id = "t1",
        .status = "published",
        .values = parsed.array.items,
    };

    try std.testing.expectEqualStrings("Hello", title_of(found, "title").?);
    try std.testing.expect(title_of(found, "name") == null);
    try std.testing.expect(title_of(found, "missing") == null);
}
