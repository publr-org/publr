//! The field groups a built plugin registers, said on stderr by `plugin build`: each by the
//! name its values are kept under (what another plugin's remote record lists) and where it
//! is placed.
const std = @import("std");

const groups_max: u32 = 64;

const Declared = struct {
    custom_fields: []const Group = &.{},
};

const Group = struct {
    handle: []const u8,
    name: []const u8 = "",
    group: struct {
        location: []const struct {
            rules: []const struct {
                field: []const u8,
                value: []const u8 = "",
            } = &.{},
        } = &.{},
    } = .{},
};

/// `restaurant keeps its field groups as: restaurant_menu (Menu) on products.variant`.
pub fn say(arena: std.mem.Allocator, name: []const u8, manifest: std.json.Value) !void {
    std.debug.assert(name.len > 0);
    std.debug.assert(manifest == .object);

    const declared = try std.json.parseFromValueLeaky(Declared, arena, manifest, .{
        .ignore_unknown_fields = true,
    });

    if (declared.custom_fields.len == 0) {
        return;
    }

    std.debug.assert(declared.custom_fields.len <= groups_max);
    std.debug.print("publr plugin build: {s} keeps its field groups as:\n", .{name});

    for (declared.custom_fields) |group| {
        std.debug.print("  - {s} ({s}) on {s}\n", .{
            group.handle,
            group.name,
            try places_of(arena, group),
        });
    }
}

/// Where a group goes, as its location names it: a type's handle, else the destination.
fn places_of(arena: std.mem.Allocator, group: Group) ![]const u8 {
    std.debug.assert(group.handle.len > 0);
    std.debug.assert(group.group.location.len <= groups_max);

    var places: std.ArrayList(u8) = .empty;

    for (group.group.location) |alternative| {
        var place: []const u8 = "";

        for (alternative.rules) |rule| {
            const type_rule = std.mem.eql(u8, rule.field, "type");
            const destination = std.mem.eql(u8, rule.field, "destination");

            if (type_rule or (destination and place.len == 0)) {
                place = rule.value;
            }
        }

        if (place.len == 0) {
            continue;
        }

        if (places.items.len > 0) {
            try places.appendSlice(arena, ", ");
        }

        try places.appendSlice(arena, place);
    }

    return if (places.items.len > 0) places.items else "where its rules place it";
}

test "a group's places: the types its location names, else its destination" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const manifest =
        \\{"custom_fields":[{"handle":"rest_menu","name":"Menu","group":{"location":[
        \\{"rules":[{"field":"destination","value":"content"},
        \\{"field":"type","value":"products.variant"}]},
        \\{"rules":[{"field":"destination","value":"user"}]}]}}]}
    ;
    const declared = try std.json.parseFromSliceLeaky(Declared, arena, manifest, .{
        .ignore_unknown_fields = true,
    });

    try std.testing.expectEqualStrings(
        "products.variant, user",
        try places_of(arena, declared.custom_fields[0]),
    );
}
