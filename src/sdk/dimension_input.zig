//! What a read asks for in each of the site's dimensions, taken the way a caller says it: a
//! flag per dimension on the command line (`--language pl --variation b`), a key per
//! dimension in JSON (`{"language":"pl"}`). An operation takes it as a field of this type;
//! the adapters gather into it whatever is not one of the operation's own fields, and the
//! operation checks the names against the site's dimensions.
const std = @import("std");
const model_dimension = @import("../model/dimension.zig");

pub const Pair = model_dimension.Pair;

pub const Dimensions = @import("../publr/dimension_input.zig").Dimensions;

/// The name of `In`'s field of type `Dimensions`, if it has one.
pub fn field_of(comptime In: type) ?[]const u8 {
    comptime {
        std.debug.assert(@typeInfo(In) == .@"struct");

        for (std.meta.fieldNames(In), std.meta.fieldTypes(In)) |field_name, FieldType| {
            if (FieldType == Dimensions) {
                return field_name;
            }
        }

        return null;
    }
}

/// `text`, a JSON object for `In`, read as one, each top-level key that is none of `In`'s
/// fields moved under its `Dimensions` field: `{"id":"x","language":"pl"}` reads as
/// `{"id":"x","dimensions":{"language":"pl"}}`. Parsed once, never written back.
pub fn parse(
    comptime In: type,
    arena: std.mem.Allocator,
    text: []const u8,
    options: std.json.ParseOptions,
) !In {
    std.debug.assert(text.len <= 64 << 20);

    const json = @import("../lib/json.zig");

    if (comptime field_of(In) == null) {
        // JSON at the edge: the input REST, the CLI or MCP sent (`adapters/rest`, `call_json`).
        return json.parse(In, arena, text, options);
    }

    if (!json.nesting_fits(text)) {
        return error.NestingTooDeep;
    }

    // JSON at the edge: the input REST, the CLI or MCP sent (`adapters/rest`, `call_json`).
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    const lifted = try arranged(In, arena, value) orelse value;

    return std.json.parseFromValueLeaky(In, arena, lifted, options);
}

/// `value`, an object already read, as `In`: as `parse` reads text, each top-level key that is
/// none of `In`'s fields moved under its `Dimensions` field. No text between.
pub fn parse_tree(
    comptime In: type,
    arena: std.mem.Allocator,
    value: std.json.Value,
    options: std.json.ParseOptions,
) !In {
    std.debug.assert(value != .number_string or value.number_string.len > 0);

    if (comptime field_of(In) == null) {
        return std.json.parseFromValueLeaky(In, arena, value, options);
    }

    const lifted = try arranged(In, arena, value) orelse value;

    return std.json.parseFromValueLeaky(In, arena, lifted, options);
}

/// `value` with each top-level key that is none of `In`'s fields moved under its
/// `Dimensions` field; null when nothing moves.
fn arranged(comptime In: type, arena: std.mem.Allocator, value: std.json.Value) !?std.json.Value {
    std.debug.assert(value != .number_string or value.number_string.len > 0);

    const target = comptime field_of(In).?;

    if (value != .object) {
        return null;
    }

    var gathered: std.json.ObjectMap = .empty;
    var kept: std.json.ObjectMap = .empty;
    var entries = value.object.iterator();

    while (entries.next()) |entry| {
        const own = own_field(In, entry.key_ptr.*);
        const map = if (own) &kept else &gathered;

        try map.put(arena, entry.key_ptr.*, entry.value_ptr.*);
    }

    if (gathered.count() == 0) {
        return null;
    }

    if (kept.get(target)) |given| {
        if (given == .object) {
            var named = given.object.iterator();

            while (named.next()) |entry| {
                try gathered.put(arena, entry.key_ptr.*, entry.value_ptr.*);
            }
        }
    }

    try kept.put(arena, target, .{
        .object = gathered,
    });

    return .{
        .object = kept,
    };
}

fn own_field(comptime In: type, name: []const u8) bool {
    comptime std.debug.assert(@typeInfo(In) == .@"struct");

    inline for (comptime std.meta.fieldNames(In)) |field_name| {
        if (std.mem.eql(u8, field_name, name)) {
            return true;
        }
    }

    return false;
}

test "a key per dimension: read, written, gathered from beside an operation's own fields" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const In = struct {
        id: []const u8,
        dimensions: Dimensions = .{},
    };
    const text = "{\"id\":\"r1\",\"language\":\"pl\",\"variation\":\"b\"}";
    const in = try parse(In, arena, text, .{});

    try std.testing.expectEqualStrings("r1", in.id);
    try std.testing.expectEqual(@as(usize, 2), in.dimensions.pairs.len);

    const written = try std.json.Stringify.valueAlloc(arena, in.dimensions, .{});
    const bare = try parse(In, arena, "{\"id\":\"r1\"}", .{});

    try std.testing.expect(std.mem.indexOf(u8, written, "\"language\":\"pl\"") != null);
    try std.testing.expectEqual(@as(usize, 0), bare.dimensions.pairs.len);

    const Plain = struct {
        id: []const u8,
    };

    try std.testing.expectEqualStrings("r1", (try parse(Plain, arena, text, .{
        .ignore_unknown_fields = true,
    })).id);
    try std.testing.expectError(
        error.UnexpectedToken,
        std.json.parseFromSliceLeaky(In, arena, "{\"id\":\"r\",\"dimensions\":[1]}", .{}),
    );
}
