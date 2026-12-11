//! A definition as it is stored: keys added since the previous minor release are left out
//! while they hold their defaults, so that release can still read the database after a
//! step back (`.agents/specs/updates.md`: a minor's database runs the minor before it).
//! A key comes off these lists once the release before has it.

const std = @import("std");

/// A type's or a taxonomy's own keys added in 0.10.0.
pub const definition_keys = [_][]const u8{
    "vault",
    "vault_rule",
    "vault_choices",
    "access",
    "sign_in_message",
    "access_message",
};

/// A field's own keys added in 0.10.0, at any depth of `fields`.
pub const field_keys = [_][]const u8{
    "read_only",
    "encrypted",
    "lookup",
};

pub const Error = error{OutOfMemory};

/// `encoded` (a definition's JSON) without the listed keys that hold their defaults: null,
/// false, an empty string or an empty list. Numbers stay as they were written.
pub fn leave_out_defaults(arena: std.mem.Allocator, encoded: []const u8) Error![]const u8 {
    std.debug.assert(encoded.len > 0);

    var parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, encoded, .{
        .parse_numbers = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Not an object this file knows: stored as it was given.
        else => return encoded,
    };

    if (parsed != .object) {
        return encoded;
    }

    leave_out(&parsed.object, &definition_keys);
    in_fields(&parsed.object);

    return std.json.Stringify.valueAlloc(arena, parsed, .{}) catch error.OutOfMemory;
}

fn in_fields(object: *std.json.ObjectMap) void {
    std.debug.assert(object.count() <= std.math.maxInt(u32));

    const fields = object.getPtr("fields") orelse return;

    if (fields.* != .array) {
        return;
    }

    for (fields.array.items) |*item| {
        if (item.* == .object) {
            leave_out(&item.object, &field_keys);
            in_fields(&item.object);
        }
    }
}

fn leave_out(object: *std.json.ObjectMap, comptime keys: []const []const u8) void {
    comptime std.debug.assert(keys.len > 0);

    inline for (keys) |key| {
        if (object.get(key)) |value| {
            if (at_default(value)) {
                _ = object.orderedRemove(key);
            }
        }
    }
}

fn at_default(value: std.json.Value) bool {
    // Numbers are read as written (`parse_numbers = false`), never as integers or floats.
    std.debug.assert(value != .integer and value != .float);

    return switch (value) {
        .null => true,
        .bool => |on| !on,
        .string => |text| text.len == 0,
        .array => |items| items.items.len == 0,
        else => false,
    };
}

test "keys newer than the release before are left out at their defaults, set ones kept" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const given =
        \\{"handle":"post","vault":null,"access":[],"sign_in_message":"Members only",
        \\"fields":[{"name":"price","read_only":false,"encrypted":true,"min":1.50,
        \\"fields":[{"name":"inner","lookup":false}]}]}
    ;
    const stored = try leave_out_defaults(arena, given);

    try std.testing.expectEqualStrings("{\"handle\":\"post\",\"sign_in_message\":" ++
        "\"Members only\",\"fields\":[{\"name\":\"price\",\"encrypted\":true," ++
        "\"min\":1.50,\"fields\":[{\"name\":\"inner\"}]}]}", stored);
}
