//! Whether two values are the same, compared as they lie: no text written for either side.
//! A struct field by field, a slice item by item, a JSON value key by key (in any order).
const std = @import("std");

const Value = std.json.Value;

/// Two values of one type the same, deeply.
pub fn deep(left: anytype, right: @TypeOf(left)) bool {
    const Shape = @TypeOf(left);

    if (Shape == Value) {
        return values(left, right);
    }

    switch (@typeInfo(Shape)) {
        .@"struct" => |info| {
            if (comptime @hasDecl(Shape, "written") and @hasField(Shape, "bytes")) {
                return std.mem.eql(u8, left.bytes, right.bytes);
            }

            if (comptime @hasDecl(Shape, "written") and @hasField(Shape, "text")) {
                return std.mem.eql(u8, left.text, right.text);
            }

            inline for (info.field_names) |name| {
                if (!deep(@field(left, name), @field(right, name))) {
                    return false;
                }
            }

            return true;
        },
        .optional => {
            if (left == null or right == null) {
                return left == null and right == null;
            }

            return deep(left.?, right.?);
        },
        .pointer => |info| switch (info.size) {
            .slice => {
                if (left.len != right.len) {
                    return false;
                }

                if (comptime info.child == u8) {
                    return std.mem.eql(u8, left, right);
                }

                for (left, right) |one, other| {
                    if (!deep(one, other)) {
                        return false;
                    }
                }

                return true;
            },
            .one => return left == right or deep(left.*, right.*),
            else => return left == right,
        },
        .array => {
            for (left, right) |one, other| {
                if (!deep(one, other)) {
                    return false;
                }
            }

            return true;
        },
        .@"union" => |info| {
            if (info.tag_type == null) {
                @compileError("an untagged union cannot be compared: " ++ @typeName(Shape));
            }

            if (std.meta.activeTag(left) != std.meta.activeTag(right)) {
                return false;
            }

            switch (left) {
                inline else => |payload, tag| return deep(payload, @field(right, @tagName(tag))),
            }
        },
        else => return left == right,
    }
}

/// Two JSON values the same: numbers by what they are worth (an integer and a float of one
/// worth are the same), objects key by key in any order.
pub fn values(left: Value, right: Value) bool {
    std.debug.assert(left != .number_string or left.number_string.len > 0);

    switch (left) {
        .null => return right == .null,
        .bool => |one| return right == .bool and right.bool == one,
        .string, .number_string => |one| return switch (right) {
            .string, .number_string => |other| std.mem.eql(u8, one, other),
            else => false,
        },
        .integer => |one| return switch (right) {
            .integer => |other| one == other,
            .float => |other| @as(f64, @floatFromInt(one)) == other,
            else => false,
        },
        .float => |one| return switch (right) {
            .float => |other| one == other,
            .integer => |other| one == @as(f64, @floatFromInt(other)),
            else => false,
        },
        .array => |one| {
            if (right != .array or right.array.items.len != one.items.len) {
                return false;
            }

            for (one.items, right.array.items) |item, other| {
                if (!values(item, other)) {
                    return false;
                }
            }

            return true;
        },
        .object => |one| {
            if (right != .object or right.object.count() != one.count()) {
                return false;
            }

            var entries = one.iterator();

            while (entries.next()) |entry| {
                const other = right.object.get(entry.key_ptr.*) orelse return false;

                if (!values(entry.value_ptr.*, other)) {
                    return false;
                }
            }

            return true;
        },
    }
}

test "values compare as they lie" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first = "{\"a\":1,\"b\":[true,\"x\"]}";
    const second = "{\"b\":[true,\"x\"],\"a\":1.0}";
    const third = "{\"b\":[true,\"y\"],\"a\":1}";
    const one = try std.json.parseFromSliceLeaky(Value, arena, first, .{});
    const same = try std.json.parseFromSliceLeaky(Value, arena, second, .{});
    const other = try std.json.parseFromSliceLeaky(Value, arena, third, .{});

    try std.testing.expect(values(one, same));
    try std.testing.expect(!values(one, other));

    const Line = struct {
        name: []const u8,
        tags: []const []const u8 = &.{},
        count: ?u32 = null,
        kind: union(enum) {
            none,
            some: u8,
        } = .none,
    };
    const line: Line = .{
        .name = "a",
        .tags = &.{ "x", "y" },
        .count = 2,
        .kind = .{
            .some = 1,
        },
    };
    const line_same: Line = .{
        .name = "a",
        .tags = &.{ "x", "y" },
        .count = 2,
        .kind = .{
            .some = 1,
        },
    };
    const line_other: Line = .{
        .name = "a",
        .tags = &.{"x"},
        .count = 2,
        .kind = .{
            .some = 1,
        },
    };

    try std.testing.expect(deep(line, line_same));
    try std.testing.expect(!deep(line, line_other));
}
