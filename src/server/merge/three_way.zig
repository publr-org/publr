//! Three ways, part by part: a unit changed on two sides since a common base keeps what
//! each side changed, and a part both changed differently is a conflict, never overwritten.
//! A part is a column of the unit's own row (a record's status, a type's definition), the
//! rows of one field in one slot (a record's `title` as published), or one file.
const std = @import("std");
const units = @import("units.zig");
const rows = @import("rows.zig");
const definitions = @import("definitions.zig");

/// Columns that change with every write: taken from the side that changed last, never
/// compared.
const volatile_columns = [_][]const u8{ "updated_at", "updated_by", "version" };
const parts_max: u32 = 100_000;

pub const Result = struct {
    /// The merged state; empty when the unit goes.
    state: []const u8,
    /// The parts both sides changed differently and no choice settled: ours kept for each.
    conflicts: []const []const u8 = &.{},
    /// Each of those parts' values in the base, here and there, to choose between.
    parts: []const Part = &.{},
    /// Nothing to write: the result is what ours already is.
    unchanged: bool = false,
};

/// A conflicting part's values on each side: a field's values in order, a column's value,
/// a file's hash; none where the side does not have it.
pub const Part = struct {
    name: []const u8,
    base: []const std.json.Value,
    ours: []const std.json.Value,
    theirs: []const std.json.Value,
};

/// How a conflicting part is settled: kept as here, taken from there, or made these values
/// (both sides' changes, put together by a person).
pub const Take = enum { ours, theirs, values };

pub const Choice = struct {
    part: []const u8,
    take: Take,
    values: []const std.json.Value = &.{},
};

/// The whole unit removed on one side and changed on the other: its one part.
pub const removed_there = "removed there, changed here";
pub const removed_here = "removed here, changed there";

pub const Parts = std.StringArrayHashMapUnmanaged(std.json.Value);

pub fn three_way(
    arena: std.mem.Allocator,
    kind: units.Kind,
    base: []const u8,
    ours: []const u8,
    theirs: []const u8,
) !Result {
    return resolve(arena, kind, base, ours, theirs, &.{});
}

/// Three ways, with the choices made for parts that conflict; a part with no choice stays a
/// conflict.
pub fn resolve(
    arena: std.mem.Allocator,
    kind: units.Kind,
    base: []const u8,
    ours: []const u8,
    theirs: []const u8,
    choices: []const Choice,
) !Result {
    if (std.mem.eql(u8, ours, theirs) or std.mem.eql(u8, base, theirs)) {
        return .{
            .state = ours,
            .unchanged = true,
        };
    }

    if (std.mem.eql(u8, base, ours)) {
        return .{
            .state = theirs,
        };
    }

    if (theirs.len == 0 or ours.len == 0) {
        const name = if (theirs.len == 0) removed_there else removed_here;

        if (choice_of(choices, name)) |choice| {
            const state = if (choice.take == .theirs) theirs else ours;

            return .{
                .state = state,
                .unchanged = std.mem.eql(u8, state, ours),
            };
        }

        const part: Part = .{
            .name = name,
            .base = &.{},
            .ours = &.{},
            .theirs = &.{},
        };

        return .{
            .state = ours,
            .conflicts = try arena.dupe([]const u8, &.{name}),
            .parts = try arena.dupe(Part, &.{part}),
        };
    }

    const base_parts = try parts_of(arena, kind, base);
    const our_parts = try parts_of(arena, kind, ours);
    const their_parts = try parts_of(arena, kind, theirs);
    var merged: Parts = .empty;
    var conflicts: std.ArrayList([]const u8) = .empty;
    var conflicting: std.ArrayList(Part) = .empty;
    var names: Parts = .empty;

    for ([_]Parts{ base_parts, our_parts, their_parts }) |side| {
        for (side.keys()) |name| {
            try names.put(arena, name, .null);
        }
    }

    for (names.keys()) |name| {
        const from_base = base_parts.get(name);
        const from_ours = our_parts.get(name);
        const from_theirs = their_parts.get(name);
        const kept = try same(arena, from_theirs, from_base) or
            try same(arena, from_ours, from_theirs);
        const chosen = if (kept)
            from_ours
        else if (try same(arena, from_ours, from_base))
            from_theirs
        else if (is_derived(kind, name))
            from_ours
        else if (choice_of(choices, name)) |choice|
            try chosen_of(arena, choice, from_ours, from_theirs)
        else blk: {
            try conflicts.append(arena, name);
            try conflicting.append(arena, .{
                .name = name,
                .base = try values_of(arena, from_base),
                .ours = try values_of(arena, from_ours),
                .theirs = try values_of(arena, from_theirs),
            });
            break :blk from_ours;
        };

        if (chosen) |value| {
            try merged.put(arena, name, value);
        }
    }

    std.debug.assert(merged.count() <= names.count());
    std.debug.assert(conflicts.items.len == conflicting.items.len);

    const unchanged = conflicts.items.len == 0 and try same_parts(arena, merged, our_parts);
    const state = try assemble(arena, kind, merged, ours, theirs, base);

    return .{
        .state = state,
        .conflicts = conflicts.items,
        .parts = conflicting.items,
        .unchanged = unchanged,
    };
}

fn choice_of(choices: []const Choice, name: []const u8) ?Choice {
    std.debug.assert(name.len > 0);

    for (choices) |choice| {
        if (std.mem.eql(u8, choice.part, name)) {
            return choice;
        }
    }

    return null;
}

/// The part as a choice makes it: one side's, or the values given, laid out as the side
/// that has the part lays out its rows (a field's values one row each, in order).
fn chosen_of(
    arena: std.mem.Allocator,
    choice: Choice,
    ours: ?std.json.Value,
    theirs: ?std.json.Value,
) !?std.json.Value {
    switch (choice.take) {
        .ours => return ours,
        .theirs => return theirs,
        .values => {},
    }

    const shape = ours orelse theirs orelse return error.InvalidChoice;

    if (shape != .array) {
        // A column or a file: one value.

        if (choice.values.len != 1) {
            return error.InvalidChoice;
        }

        return choice.values[0];
    }

    if (choice.values.len == 0) {
        return null;
    }

    if (shape.array.items.len == 0) {
        return error.InvalidChoice;
    }

    const template = shape.array.items[0];
    var rows_made: std.json.Array = .init(arena);

    for (choice.values, 0..) |value, ordinal| {
        var row: std.json.ObjectMap = .empty;
        var columns = template.object.iterator();

        while (columns.next()) |column| {
            try row.put(arena, column.key_ptr.*, column.value_ptr.*);
        }

        try row.put(arena, "ordinal", .{
            .integer = @intCast(ordinal),
        });
        try row.put(arena, "value", value);
        try rows_made.append(.{
            .object = row,
        });
    }

    return .{
        .array = rows_made,
    };
}

/// A part's values as a person reads them: a field's in order, a column's or a file's one.
pub fn values_of(arena: std.mem.Allocator, part: ?std.json.Value) ![]const std.json.Value {
    const value = part orelse return &.{};

    if (value != .array) {
        return arena.dupe(std.json.Value, &.{value});
    }

    const rows_found = try arena.dupe(std.json.Value, value.array.items);

    std.debug.assert(rows_found.len == value.array.items.len);

    std.mem.sort(std.json.Value, rows_found, {}, by_ordinal);

    const found = try arena.alloc(std.json.Value, rows_found.len);

    for (rows_found, found) |row, *item| {
        item.* = row.object.get("value") orelse .null;
    }

    return found;
}

fn by_ordinal(_: void, left: std.json.Value, right: std.json.Value) bool {
    return number_of(left, "ordinal") < number_of(right, "ordinal");
}

pub fn is_derived(kind: units.Kind, name: []const u8) bool {
    std.debug.assert(name.len > 0);

    const hash = std.mem.indexOfScalar(u8, name, '#') orelse return false;

    for (rows.tables_of(kind)) |table| {
        if (table.derived and std.mem.eql(u8, table.name, name[0..hash])) {
            return true;
        }
    }

    return false;
}

/// Whether the two values are the same. Out of memory is an error, never "different": a
/// merge would take the wrong side or show a conflict that is not there.
pub fn same(
    arena: std.mem.Allocator,
    left: ?std.json.Value,
    right: ?std.json.Value,
) error{OutOfMemory}!bool {
    _ = arena;

    const left_value = left orelse return right == null;
    const right_value = right orelse return false;

    // Compared as they lie: no text written for either side.
    return @import("../../publr/equal.zig").values(left_value, right_value);
}

fn same_parts(arena: std.mem.Allocator, left: Parts, right: Parts) error{OutOfMemory}!bool {
    std.debug.assert(left.count() <= parts_max);
    std.debug.assert(right.count() <= parts_max);

    if (left.count() != right.count()) {
        return false;
    }

    for (left.keys(), left.values()) |name, value| {
        if (!try same(arena, value, right.get(name))) {
            return false;
        }
    }

    return true;
}

/// A state's parts by name: `<table>.<column>` of the unit's own row (but the columns that
/// change with every write), `<table>#<slot>.<field>` for the rows of one field, `file:<path>`.
pub fn parts_of(arena: std.mem.Allocator, kind: units.Kind, state: []const u8) !Parts {
    var parts: Parts = .empty;

    if (state.len == 0) {
        return parts;
    }

    // JSON at the edge: the unit's canonical state, as merge keeps it in `merge_states`.
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, state, .{});

    for (rows.tables_of(kind)) |table| {
        for (units.rows_in(value, table.name)) |row| {
            if (table.parent) {
                try own_row_parts(arena, &parts, table.name, row);
            } else if (table.columns) {
                try column_parts(arena, &parts, table.name, row);
            } else if (is_field_group(table.name)) {
                try field_group_parts(arena, &parts, row);
            } else {
                try grouped(arena, &parts, table.name, row);
            }
        }
    }

    for (try units.entries_in(arena, value)) |entry| {
        const name = try std.fmt.allocPrint(arena, "file:{s}", .{entry.path});

        try parts.put(arena, name, .{
            .string = entry.hash,
        });
    }

    std.debug.assert(parts.count() <= parts_max);

    return parts;
}

/// Whether `ours` has a part `theirs` changed back as `base` has it: undone there, whole or in
/// part. A unit removed is not one set back.
pub fn set_back(
    arena: std.mem.Allocator,
    kind: units.Kind,
    base: []const u8,
    ours: []const u8,
    theirs: []const u8,
) !bool {
    std.debug.assert(!std.mem.eql(u8, ours, theirs));

    if (ours.len == 0) {
        return false;
    }

    const base_parts = try parts_of(arena, kind, base);
    const our_parts = try parts_of(arena, kind, ours);
    const their_parts = try parts_of(arena, kind, theirs);

    for ([_]Parts{ base_parts, their_parts }) |side| {
        for (side.keys()) |name| {
            const was = base_parts.get(name);
            const changed = !try same(arena, their_parts.get(name), was);

            if (changed and !is_derived(kind, name) and
                try same(arena, our_parts.get(name), was))
            {
                return true;
            }
        }
    }

    return false;
}

fn is_field_group(table: []const u8) bool {
    return std.mem.eql(u8, table, "field_groups");
}

const field_group_row = "field_groups#row";

/// A type's or taxonomy's field group: its row without the definition, and the definition
/// field by field.
fn field_group_parts(arena: std.mem.Allocator, parts: *Parts, row: std.json.Value) !void {
    std.debug.assert(row == .object);

    var shell: std.json.ObjectMap = .empty;
    var iterator = row.object.iterator();

    while (iterator.next()) |column| {
        if (!std.mem.eql(u8, column.key_ptr.*, "definition")) {
            try shell.put(arena, column.key_ptr.*, column.value_ptr.*);
        }
    }

    try parts.put(arena, field_group_row, .{
        .object = shell,
    });

    if (row.object.get("definition")) |definition| {
        if (definition == .string) {
            try definitions.split(arena, parts, definition.string);
        }
    }
}

/// A field group's definition as it is on one side, to order the merged fields by.
fn definition_in(state: std.json.Value) ?[]const u8 {
    const found = units.rows_in(state, "field_groups");

    std.debug.assert(found.len <= 1 << 24);

    if (found.len == 0) {
        return null;
    }

    const definition = found[0].object.get("definition") orelse return null;

    return if (definition == .string) definition.string else null;
}

fn own_row_parts(
    arena: std.mem.Allocator,
    parts: *Parts,
    table: []const u8,
    row: std.json.Value,
) !void {
    std.debug.assert(table.len > 0);

    var iterator = row.object.iterator();

    while (iterator.next()) |column| {
        if (is_volatile(column.key_ptr.*)) {
            continue;
        }

        if (is_field_group(table) and std.mem.eql(u8, column.key_ptr.*, "definition")) {
            if (column.value_ptr.* == .string) {
                try definitions.split(arena, parts, column.value_ptr.string);
            }

            continue;
        }

        const name = try std.fmt.allocPrint(arena, "{s}.{s}", .{ table, column.key_ptr.* });

        try parts.put(arena, name, column.value_ptr.*);
    }
}

/// A row compared column by column, each its own part: `media.filename`.
fn column_parts(
    arena: std.mem.Allocator,
    parts: *Parts,
    table: []const u8,
    row: std.json.Value,
) !void {
    std.debug.assert(table.len > 0);
    std.debug.assert(row == .object);

    var iterator = row.object.iterator();

    while (iterator.next()) |column| {
        const name = try std.fmt.allocPrint(arena, "{s}.{s}", .{ table, column.key_ptr.* });

        try parts.put(arena, name, column.value_ptr.*);
    }
}

/// The row of a table compared column by column, from its merged columns; null when none.
fn column_row(arena: std.mem.Allocator, table: []const u8, merged: Parts) !?std.json.Value {
    std.debug.assert(table.len > 0);

    var row: std.json.ObjectMap = .empty;
    const prefix = try std.fmt.allocPrint(arena, "{s}.", .{table});

    for (merged.keys(), merged.values()) |name, value| {
        if (std.mem.startsWith(u8, name, prefix)) {
            try row.put(arena, name[prefix.len..], value);
        }
    }

    if (row.count() == 0) {
        return null;
    }

    return .{
        .object = row,
    };
}

/// A row of a value table joins the part of its slot and field: one field's rows in one
/// slot change together.
fn grouped(arena: std.mem.Allocator, parts: *Parts, table: []const u8, row: std.json.Value) !void {
    std.debug.assert(table.len > 0);

    const slot = text_of(row.object.get("slot"));
    const field = text_of(row.object.get("field"));
    const name = try std.fmt.allocPrint(arena, "{s}#{s}.{s}", .{ table, slot, field });
    const entry = try parts.getOrPut(arena, name);

    if (!entry.found_existing) {
        entry.value_ptr.* = .{
            .array = .init(arena),
        };
    }

    try entry.value_ptr.array.append(row);
}

fn text_of(value: ?std.json.Value) []const u8 {
    const found = value orelse return "";
    const text = switch (found) {
        .string => |string| string,
        else => "",
    };

    std.debug.assert(found == .string or text.len == 0);

    return text;
}

fn is_volatile(column: []const u8) bool {
    std.debug.assert(column.len > 0);

    for (volatile_columns) |name| {
        if (std.mem.eql(u8, name, column)) {
            return true;
        }
    }

    return false;
}

/// The merged parts as one state: the unit's own row from its columns, with what changes
/// on every write from the side changed last, and a version past both; the grouped rows and
/// the files as they are.
fn assemble(
    arena: std.mem.Allocator,
    kind: units.Kind,
    merged: Parts,
    ours: []const u8,
    theirs: []const u8,
    base: []const u8,
) ![]const u8 {
    std.debug.assert(ours.len > 0 and theirs.len > 0);

    var tables: std.json.ObjectMap = .empty;
    var listed: std.json.ObjectMap = .empty;
    // JSON at the edge: our canonical state, as merge keeps it in `merge_states`.
    const our_value = try std.json.parseFromSliceLeaky(std.json.Value, arena, ours, .{});
    // JSON at the edge: their canonical state, as merge keeps it in `merge_states`.
    const their_value = try std.json.parseFromSliceLeaky(std.json.Value, arena, theirs, .{});

    for (rows.tables_of(kind)) |table| {
        var table_rows: std.json.Array = .init(arena);

        if (table.parent) {
            if (try own_row(arena, table.name, merged, our_value, their_value, base)) |row| {
                try table_rows.append(row);
            }
        } else if (table.columns) {
            if (try column_row(arena, table.name, merged)) |row| {
                try table_rows.append(row);
            }
        } else if (is_field_group(table.name)) {
            if (merged.get(field_group_row)) |shell| {
                var row: std.json.ObjectMap = .empty;
                var columns = shell.object.iterator();

                while (columns.next()) |column| try row.put(
                    arena,
                    column.key_ptr.*,
                    column.value_ptr.*,
                );

                const joined = try definitions.join(
                    arena,
                    merged,
                    definition_in(our_value),
                    definition_in(their_value),
                );

                if (joined) |text| try row.put(arena, "definition", .{
                    .string = text,
                });

                try table_rows.append(.{
                    .object = row,
                });
            }
        } else {
            for (merged.keys(), merged.values()) |name, value| {
                const prefix = try std.fmt.allocPrint(arena, "{s}#", .{table.name});

                if (std.mem.startsWith(u8, name, prefix)) {
                    try table_rows.appendSlice(value.array.items);
                }
            }
        }

        if (table_rows.items.len > 0) {
            try tables.put(arena, table.name, .{
                .array = table_rows,
            });
        }
    }

    for (merged.keys(), merged.values()) |name, value| {
        if (std.mem.startsWith(u8, name, "file:")) {
            try listed.put(arena, name["file:".len..], value);
        }
    }

    if (tables.count() == 0 and listed.count() == 0) {
        return "";
    }

    var state: std.json.ObjectMap = .empty;

    try state.put(arena, "rows", .{
        .object = tables,
    });
    try state.put(arena, "files", .{
        .object = listed,
    });

    // JSON at the edge: the merged canonical state, kept by hash in `merge_states`.
    return std.json.Stringify.valueAlloc(arena, std.json.Value{
        .object = state,
    }, .{});
}

fn own_row(
    arena: std.mem.Allocator,
    table: []const u8,
    merged: Parts,
    ours: std.json.Value,
    theirs: std.json.Value,
    base: []const u8,
) !?std.json.Value {
    std.debug.assert(table.len > 0);

    var row: std.json.ObjectMap = .empty;
    const prefix = try std.fmt.allocPrint(arena, "{s}.", .{table});

    for (merged.keys(), merged.values()) |name, value| {
        if (std.mem.startsWith(u8, name, prefix)) {
            try row.put(arena, name[prefix.len..], value);
        }
    }

    if (row.count() == 0) {
        return null;
    }

    if (is_field_group(table)) {
        const joined = try definitions.join(
            arena,
            merged,
            definition_in(ours),
            definition_in(theirs),
        );

        if (joined) |text| try row.put(arena, "definition", .{
            .string = text,
        });
    }

    const our_row = first_row(ours, table);
    const their_row = first_row(theirs, table);
    const latest = if (number_of(their_row, "updated_at") >= number_of(our_row, "updated_at"))
        their_row
    else
        our_row;

    for (volatile_columns) |column| {
        if (latest) |found| {
            if (found.object.get(column)) |value| {
                try row.put(arena, column, value);
            }
        }
    }

    if (our_row != null and their_row != null and base.len > 0) {
        const version = @max(number_of(our_row, "version"), number_of(their_row, "version"));

        try row.put(arena, "version", .{
            .integer = version + 1,
        });
    }

    return .{
        .object = row,
    };
}

fn first_row(state: std.json.Value, table: []const u8) ?std.json.Value {
    const found = units.rows_in(state, table);

    return if (found.len == 0) null else found[0];
}

fn number_of(row: ?std.json.Value, column: []const u8) i64 {
    std.debug.assert(column.len > 0);

    const found = row orelse return 0;
    const value = found.object.get(column) orelse return 0;

    return switch (value) {
        .integer => |number| number,
        else => 0,
    };
}

fn record_state(
    title: []const u8,
    body: []const u8,
    status: []const u8,
    version: i64,
) ![]const u8 {
    std.debug.assert(title.len > 0);
    std.debug.assert(version > 0);

    return std.fmt.allocPrint(std.testing.allocator,
        \\{{"rows":{{"records":[{{"id":"r1","status":"{s}","version":{d},"updated_at":{d}}}],
        \\"record_values":[{{"field":"body","record":"r1","slot":"live","value":"{s}"}},
        \\{{"field":"title","record":"r1","slot":"live","value":"{s}"}}]}},"files":{{}}}}
    , .{ status, version, version, body, title });
}

test "each side's changes stay; the same part changed twice is a conflict" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try record_state("Hello", "First", "draft", 1);
    defer std.testing.allocator.free(base);
    const ours = try record_state("Hello there", "First", "draft", 2);
    defer std.testing.allocator.free(ours);
    const theirs = try record_state("Hello", "Second", "published", 3);
    defer std.testing.allocator.free(theirs);

    const clean = try three_way(arena, .record, base, ours, theirs);
    try std.testing.expectEqual(@as(usize, 0), clean.conflicts.len);
    try std.testing.expect(!clean.unchanged);
    try std.testing.expect(std.mem.indexOf(u8, clean.state, "Hello there") != null);
    try std.testing.expect(std.mem.indexOf(u8, clean.state, "Second") != null);
    try std.testing.expect(std.mem.indexOf(u8, clean.state, "published") != null);
    try std.testing.expect(std.mem.indexOf(u8, clean.state, "\"version\":4") != null);

    const other = try record_state("Hello again", "First", "draft", 3);
    defer std.testing.allocator.free(other);
    const clash = try three_way(arena, .record, base, ours, other);
    try std.testing.expectEqual(@as(usize, 1), clash.conflicts.len);
    try std.testing.expectEqualStrings("record_values#live.title", clash.conflicts[0]);
    try std.testing.expect(!clash.unchanged);

    try std.testing.expect((try three_way(arena, .record, base, ours, base)).unchanged);
    const taken = try three_way(arena, .record, base, base, theirs);
    try std.testing.expectEqualStrings(theirs, taken.state);
    try std.testing.expectEqualStrings("", (try three_way(arena, .record, base, base, "")).state);
    const gone = try three_way(arena, .record, base, ours, "");
    try std.testing.expectEqual(@as(usize, 1), gone.conflicts.len);
}

test "a conflict is settled by a choice: one side, or values put together" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try record_state("Hello", "First", "draft", 1);
    defer std.testing.allocator.free(base);
    const ours = try record_state("Hello there", "First", "draft", 2);
    defer std.testing.allocator.free(ours);
    const theirs = try record_state("Hello again", "First", "draft", 3);
    defer std.testing.allocator.free(theirs);
    const part = "record_values#live.title";

    const open = try resolve(arena, .record, base, ours, theirs, &.{});
    try std.testing.expectEqual(@as(usize, 1), open.parts.len);
    try std.testing.expectEqualStrings("Hello there", open.parts[0].ours[0].string);
    try std.testing.expectEqualStrings("Hello again", open.parts[0].theirs[0].string);
    try std.testing.expectEqualStrings("Hello", open.parts[0].base[0].string);

    const theirs_taken = try resolve(arena, .record, base, ours, theirs, &.{
        .{
            .part = part,
            .take = .theirs,
        },
    });
    try std.testing.expectEqual(@as(usize, 0), theirs_taken.conflicts.len);
    try std.testing.expect(std.mem.indexOf(u8, theirs_taken.state, "Hello again") != null);

    const both = try resolve(arena, .record, base, ours, theirs, &.{.{
        .part = part,
        .take = .values,
        .values = &.{.{
            .string = "Hello there, again",
        }},
    }});
    try std.testing.expectEqual(@as(usize, 0), both.conflicts.len);
    try std.testing.expect(std.mem.indexOf(u8, both.state, "Hello there, again") != null);
    try std.testing.expect(std.mem.indexOf(u8, both.state, "\"ordinal\":0") != null);

    const gone = try resolve(arena, .record, base, ours, "", &.{
        .{
            .part = removed_there,
            .take = .theirs,
        },
    });
    try std.testing.expectEqualStrings("", gone.state);
}

test "search text is made from the values: never a conflict" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base =
        \\{"rows":{"records":[{"id":"r1","status":"draft"}],
        \\"record_search":[{"field":"title","record":"r1",
        \\"slot":"live","text":"Hello"}]},"files":{}}
    ;
    const ours =
        \\{"rows":{"records":[{"id":"r1","status":"draft"}],
        \\"record_search":[{"field":"title","record":"r1","slot":"live","text":"Ours"}]},"files":{}}
    ;
    const theirs =
        \\{"rows":{"records":[{"id":"r1","status":"draft"}],
        \\"record_search":[{"field":"title","record":"r1",
        \\"slot":"live","text":"Theirs"}]},"files":{}}
    ;

    try std.testing.expectEqual(
        @as(usize, 0),
        (try three_way(arena, .record, base, ours, theirs)).conflicts.len,
    );
}

fn type_state(comptime fields: []const u8) []const u8 {
    std.debug.assert(fields.len > 0);
    return "{\"rows\":{\"content_types\":[{\"handle\":\"post\",\"id\":\"t1\"," ++
        "\"name\":\"Post\"}]," ++
        "\"field_groups\":[{\"definition\":\"{\\\"fields\\\":[" ++ fields ++ "]}\"," ++
        "\"owner\":\"t1\"," ++
        "\"scope\":\"content_types\"}]},\"files\":{}}";
}

test "a content type merges field by field: one added on a side never conflicts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const title = "{\\\"name\\\":\\\"title\\\",\\\"label\\\":\\\"Title\\\"}";
    const base = type_state(title);
    const theirs = type_state(title ++ ",{\\\"name\\\":\\\"subtitle\\\"}");
    const ours = type_state(title ++ ",{\\\"name\\\":\\\"summary\\\"}");

    const merged = try three_way(arena, .content_type, base, ours, theirs);
    try std.testing.expectEqual(@as(usize, 0), merged.conflicts.len);
    try std.testing.expect(std.mem.indexOf(u8, merged.state, "subtitle") != null);
    try std.testing.expect(std.mem.indexOf(u8, merged.state, "summary") != null);

    const relabelled = type_state("{\\\"name\\\":\\\"title\\\",\\\"label\\\":\\\"Headline\\\"}");
    const renamed = type_state("{\\\"name\\\":\\\"title\\\",\\\"label\\\":\\\"Post title\\\"}");
    const clash = try three_way(arena, .content_type, base, renamed, relabelled);
    try std.testing.expectEqual(@as(usize, 1), clash.conflicts.len);
    try std.testing.expectEqualStrings("fields~field:title", clash.conflicts[0]);
}

fn media_state(comptime alt: []const u8, comptime private: []const u8) []const u8 {
    std.debug.assert(alt.len > 0 and private.len > 0);
    return "{\"rows\":{\"records\":[{\"id\":\"m1\",\"status\":\"published\"}]," ++
        "\"record_values\":[{\"field\":\"alt\",\"ordinal\":0,\"record\":\"m1\"," ++
        "\"slot\":\"live\"," ++
        "\"value\":\"" ++ alt ++ "\"}],\"media\":[{\"filename\":\"cake.webp\",\"hash\":\"aa\"," ++
        "\"private\":" ++ private ++ ",\"record\":\"m1\"," ++
        "\"storage_key\":\"2026/11/cake-ab12.webp\"}]}," ++
        "\"files\":{}}";
}

test "a file merges as its record does, its facts column by column" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = media_state("A cake", "0");
    const ours = media_state("A cake", "1");
    const theirs = media_state("A lemon cake", "0");

    const merged = try three_way(arena, .record, base, ours, theirs);
    try std.testing.expectEqual(@as(usize, 0), merged.conflicts.len);
    try std.testing.expect(std.mem.indexOf(u8, merged.state, "A lemon cake") != null);
    try std.testing.expect(std.mem.indexOf(u8, merged.state, "\"private\":1") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, merged.state, "\"storage_key\":\"2026/11/cake-ab12.webp\"") != null,
    );

    const other = media_state("A cake", "1");
    const both = try three_way(
        arena,
        .record,
        media_state("A cake", "0"),
        other,
        media_state("A plum cake", "1"),
    );
    try std.testing.expectEqual(@as(usize, 0), both.conflicts.len);

    const clash = try three_way(arena, .record, base, media_state("A tart", "0"), theirs);
    try std.testing.expectEqual(@as(usize, 1), clash.conflicts.len);
    try std.testing.expectEqualStrings("record_values#live.alt", clash.conflicts[0]);

    const gone = try three_way(arena, .record, base, ours, "");
    try std.testing.expectEqualStrings(removed_there, gone.conflicts[0]);
}
