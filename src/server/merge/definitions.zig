//! A field group's definition (a content type's or a taxonomy's fields, a custom field
//! group) merged field by field: each field is a part of its own, so a field added on one
//! side, or a different field changed on each, merges without asking; only the same field
//! changed on both sides differently is a conflict. What the definition holds besides its
//! fields is one more part. The fields' order is never compared: it is this side's, with
//! the other side's new fields after the field they follow there.
const std = @import("std");

pub const Parts = std.StringArrayHashMapUnmanaged(std.json.Value);

/// The parts a definition's fields go into, apart from the unit's other parts.
pub const prefix = "fields~";
const shell_name = prefix ++ "shell";
const field_prefix = prefix ++ "field:";
const fields_max: u32 = 4096;

/// The definition (JSON text) as parts: one per field by name, and the rest.
pub fn split(arena: std.mem.Allocator, parts: *Parts, definition: []const u8) !void {
    std.debug.assert(definition.len > 0);

    // JSON at the edge: the definition as stored in its `definition` column.
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, definition, .{});

    if (parsed != .object) {
        return error.InvalidState;
    }

    var shell: std.json.ObjectMap = .empty;
    var iterator = parsed.object.iterator();

    while (iterator.next()) |entry| {
        if (!std.mem.eql(u8, entry.key_ptr.*, "fields")) {
            try shell.put(arena, entry.key_ptr.*, entry.value_ptr.*);
        }
    }

    try parts.put(arena, shell_name, .{
        .object = shell,
    });

    for (fields_of(parsed)) |field| {
        const name = name_of(field) orelse continue;

        try parts.put(arena, try std.fmt.allocPrint(arena, field_prefix ++ "{s}", .{name}), field);
    }
}

/// The merged parts made one definition again (JSON text); null when it has none.
pub fn join(
    arena: std.mem.Allocator,
    merged: Parts,
    ours: ?[]const u8,
    theirs: ?[]const u8,
) !?[]const u8 {
    const shell = merged.get(shell_name) orelse return null;
    const order = try order_of(arena, merged, ours, theirs);
    var fields: std.json.Array = .init(arena);

    for (order) |name| {
        const part = try std.fmt.allocPrint(arena, field_prefix ++ "{s}", .{name});

        if (merged.get(part)) |field| try fields.append(field);
    }

    var definition: std.json.ObjectMap = .empty;
    var iterator = shell.object.iterator();

    while (iterator.next()) |entry| {
        try definition.put(arena, entry.key_ptr.*, entry.value_ptr.*);
    }

    try definition.put(arena, "fields", .{
        .array = fields,
    });

    // JSON at the edge: the merged definition, stored as JSON in its `definition` column.
    return try std.json.Stringify.valueAlloc(arena, std.json.Value{
        .object = definition,
    }, .{});
}

/// This side's fields in order, then each of the other side's new fields after the one it
/// follows there (first when it follows none), then any merged field neither side lists.
fn order_of(
    arena: std.mem.Allocator,
    merged: Parts,
    ours: ?[]const u8,
    theirs: ?[]const u8,
) ![]const []const u8 {
    var order: std.ArrayList([]const u8) = .empty;
    const our_names = try names_in(arena, ours);
    const their_names = try names_in(arena, theirs);

    try order.appendSlice(arena, our_names);

    for (their_names, 0..) |name, index| {
        if (contains(order.items, name)) {
            continue;
        }

        const after = if (index == 0) null else position(order.items, their_names[index - 1]);
        const at = if (after) |found| found + 1 else if (index == 0) 0 else order.items.len;

        try order.insert(arena, at, name);
    }

    for (merged.keys()) |key| {
        if (!std.mem.startsWith(u8, key, field_prefix)) {
            continue;
        }

        const name = key[field_prefix.len..];

        if (!contains(order.items, name)) {
            try order.append(arena, name);
        }
    }

    std.debug.assert(order.items.len <= fields_max * 3);

    return order.items;
}

fn names_in(arena: std.mem.Allocator, definition: ?[]const u8) ![]const []const u8 {
    std.debug.assert(definition == null or definition.?.len <= 1 << 24);

    const text = definition orelse return &.{};
    // JSON at the edge: the definition as stored in its `definition` column.
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return &.{};
    var names: std.ArrayList([]const u8) = .empty;

    for (fields_of(parsed)) |field| {
        if (name_of(field)) |name| try names.append(arena, name);
    }

    return names.items;
}

fn fields_of(definition: std.json.Value) []const std.json.Value {
    if (definition != .object) {
        return &.{};
    }

    const fields = definition.object.get("fields") orelse return &.{};

    std.debug.assert(definition == .object);

    return if (fields == .array) fields.array.items else &.{};
}

fn name_of(field: std.json.Value) ?[]const u8 {
    if (field != .object) {
        return null;
    }

    const name = field.object.get("name") orelse return null;

    std.debug.assert(field == .object);

    return if (name == .string and name.string.len > 0) name.string else null;
}

fn contains(list: []const []const u8, wanted: []const u8) bool {
    return position(list, wanted) != null;
}

fn position(list: []const []const u8, wanted: []const u8) ?u32 {
    std.debug.assert(list.len <= 1 << 24);

    for (list, 0..) |item, index| {
        if (std.mem.eql(u8, item, wanted)) {
            return @intCast(index);
        }
    }

    return null;
}

/// The field a part is, by name; null for a part that is not one.
pub fn field_name(part: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, part, field_prefix)) {
        return null;
    }

    return part[field_prefix.len..];
}

pub fn is_shell(part: []const u8) bool {
    return std.mem.eql(u8, part, shell_name);
}

test "a field added on each side lands, after the field it follows" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var merged: Parts = .empty;
    const ours =
        \\{"name":"","fields":[{"name":"title"},{"name":"body"},{"name":"ours"}]}
    ;
    const theirs =
        \\{"name":"","fields":[{"name":"title"},{"name":"theirs"},{"name":"body"}]}
    ;

    try split(arena, &merged, ours);
    try split(arena, &merged, theirs);

    const joined = (try join(arena, merged, ours, theirs)).?;

    try std.testing.expect(
        std.mem.indexOf(
            u8,
            joined,
            "\"title\"},{\"name\":\"theirs\"},{\"name\":\"body\"},{\"name\":\"ours\"",
        ) != null,
    );
}
