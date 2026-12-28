//! A document given in part, laid over the one it changes: a field left out keeps its value,
//! inside a group as at the top. A list, a rich text or any other value is given whole; an
//! explicit null empties the field it names.
const std = @import("std");
const field = @import("field.zig");
const dimension = @import("dimension.zig");

const Def = field.Def;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

pub const Error = error{OutOfMemory};

/// `given` (one top-level field's value, or one of a group's) as `key` holds it once laid
/// over `held`: a group's own fields one by one, anything else as given.
pub fn over(
    arena: std.mem.Allocator,
    fields: []const Def,
    key: []const u8,
    held: ?Value,
    given: Value,
) Error!Value {
    return over_at(arena, fields, key, held, given, 0);
}

fn over_at(
    arena: std.mem.Allocator,
    fields: []const Def,
    key: []const u8,
    held: ?Value,
    given: Value,
    depth: u32,
) Error!Value {
    std.debug.assert(key.len > 0);
    std.debug.assert(depth <= field.depth_max);

    const parts = group_of(fields, key) orelse return given;
    const kept = held orelse return given;

    if (kept != .object or given != .object) {
        return given;
    }

    var laid = try kept.object.clone(arena);

    for (given.object.keys(), given.object.values()) |name, value| {
        if (value == .null) {
            _ = laid.orderedRemove(name);
        } else {
            const own = laid.get(name);

            try laid.put(arena, name, try over_at(arena, parts, name, own, value, depth + 1));
        }
    }

    return .{
        .object = laid,
    };
}

/// `given` with each of its groups meant whole, for a caller that sends every field a group
/// holds and leaves out the empty ones (a form, a struct, an older version): what `held` has
/// in a group and `given` leaves out is named with null, so `over` empties it.
pub fn with_whole_groups(
    arena: std.mem.Allocator,
    fields: []const Def,
    held: Value,
    given: Value,
) Error!Value {
    std.debug.assert(held == .object);
    std.debug.assert(given == .object);

    return whole_at(arena, fields, held, given, 0);
}

fn whole_at(
    arena: std.mem.Allocator,
    fields: []const Def,
    held: Value,
    given: Value,
    depth: u32,
) Error!Value {
    std.debug.assert(depth <= field.depth_max + 1);

    if (held != .object or given != .object) {
        return given;
    }

    var out = try given.object.clone(arena);

    for (given.object.keys(), given.object.values()) |key, value| {
        const parts = group_of(fields, key) orelse continue;
        const kept = held.object.get(key) orelse continue;

        try out.put(arena, key, try whole_at(arena, parts, kept, value, depth + 1));
    }

    if (depth > 0) {
        for (held.object.keys()) |key| {
            if (!given.object.contains(key)) {
                try out.put(arena, key, .null);
            }
        }
    }

    return .{
        .object = out,
    };
}

/// The fields of the group `key` names (`hero`, `hero@languages=pl`); null for any other.
fn group_of(fields: []const Def, key: []const u8) ?[]const Def {
    std.debug.assert(fields.len <= field.fields_max);

    const name = dimension.split(key).name;

    for (fields) |def| {
        if (std.mem.eql(u8, def.name, name)) {
            return if (field.is_group(def.kind)) def.fields else null;
        }
    }

    return null;
}

const test_fields = [_]Def{.{
    .name = "hero",
    .label = "Hero",
    .kind = "group",
    .fields = &.{
        .{
            .name = "title",
            .label = "Title",
            .kind = "string",
            .dimensions = &.{"languages"},
        },
        .{
            .name = "steps",
            .label = "Steps",
            .kind = "repeater",
            .fields = &.{.{
                .name = "name",
                .label = "Name",
                .kind = "string",
            }},
        },
        .{
            .name = "price",
            .label = "Price",
            .kind = "money",
        },
        .{
            .name = "link",
            .label = "Link",
            .kind = "group",
            .fields = &.{
                .{
                    .name = "url",
                    .label = "URL",
                    .kind = "url",
                },
                .{
                    .name = "text",
                    .label = "Text",
                    .kind = "string",
                },
            },
        },
    },
}};

const test_held = "{\"title\":\"One\",\"title@languages=en\":\"First\"," ++
    "\"steps\":[{\"name\":\"a\"},{\"name\":\"b\"}],\"price\":{\"PLN\":1,\"EUR\":2}," ++
    "\"link\":{\"url\":\"/a\",\"text\":\"A\"}}";

fn expect_laid(expected: []const u8, given_text: []const u8) !void {
    std.debug.assert(expected.len > 0);
    std.debug.assert(given_text.len > 0);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // JSON at the edge: a test writes documents as a caller sends them.
    const held = try std.json.parseFromSliceLeaky(Value, arena, test_held, .{});
    // JSON at the edge: the same.
    const given = try std.json.parseFromSliceLeaky(Value, arena, given_text, .{});
    const laid = try over(arena, &test_fields, "hero", held, given);
    // JSON at the edge: what a reader gets.
    const text = try std.json.Stringify.valueAlloc(arena, laid, .{});

    try std.testing.expectEqualStrings(expected, text);
}

test "a group given in part keeps the rest of it, its translations and inner groups too" {
    try expect_laid(
        "{\"title\":\"Two\",\"title@languages=en\":\"First\"," ++
            "\"steps\":[{\"name\":\"a\"},{\"name\":\"b\"}],\"price\":{\"PLN\":1,\"EUR\":2}," ++
            "\"link\":{\"url\":\"/b\",\"text\":\"A\"}}",
        "{\"title\":\"Two\",\"link\":{\"url\":\"/b\"}}",
    );
}

test "inside a group a list and a value are given whole, and null empties a field" {
    try expect_laid(
        "{\"title\":\"One\",\"steps\":[{\"name\":\"c\"}],\"price\":{\"PLN\":3}," ++
            "\"link\":{\"url\":\"/a\"}}",
        "{\"title@languages=en\":null,\"steps\":[{\"name\":\"c\"}],\"price\":{\"PLN\":3}," ++
            "\"link\":{\"text\":null}}",
    );
}

test "a group meant whole empties what it leaves out, at every depth" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const kept = "{\"note\":\"kept\",\"hero\":" ++ test_held ++ "}";
    const sent = "{\"hero\":{\"title\":\"Two\",\"link\":{\"url\":\"/a\"}}}";
    const held = try std.json.parseFromSliceLeaky(Value, arena, kept, .{});
    const given = try std.json.parseFromSliceLeaky(Value, arena, sent, .{});
    const whole = try with_whole_groups(arena, &test_fields, held, given);

    // A top-level field left out is still only left out.
    try std.testing.expectEqual(@as(usize, 1), whole.object.count());

    const hero = whole.object.get("hero").?;
    const laid = try over(arena, &test_fields, "hero", held.object.get("hero"), hero);

    try std.testing.expectEqualStrings(
        "{\"title\":\"Two\",\"link\":{\"url\":\"/a\"}}",
        try std.json.Stringify.valueAlloc(arena, laid, .{}),
    );
}
