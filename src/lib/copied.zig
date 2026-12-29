//! A value copied whole into an arena: every slice it reaches, at every depth, so nothing in
//! the copy points at memory its owner may free meanwhile (a plugin loaded again while the
//! apps compile on a thread of their own). Function pointers are code, kept as they are;
//! other pointers are refused at compile time.
const std = @import("std");

/// `value` with everything it reaches in `arena`.
pub fn copy(arena: std.mem.Allocator, comptime Value: type, value: Value) error{OutOfMemory}!Value {
    switch (@typeInfo(Value)) {
        .bool, .int, .float, .@"enum", .void, .comptime_int, .null => return value,
        .optional => |optional| {
            const inner = value orelse return null;

            return try copy(arena, optional.child, inner);
        },
        .array => |array| {
            var out: Value = undefined;

            for (value, &out) |item, *slot| {
                slot.* = try copy(arena, array.child, item);
            }

            return out;
        },
        .@"struct" => |info| {
            var out: Value = value;

            inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                if (!attrs.@"comptime") {
                    const inner = @field(value, name);

                    @field(out, name) = try copy(arena, Field, inner);
                }
            }

            return out;
        },
        .@"union" => |info| {
            if (info.tag_type == null) {
                @compileError("an untagged union cannot be copied: " ++ @typeName(Value));
            }

            switch (value) {
                inline else => |payload, tag| {
                    const Payload = @TypeOf(payload);

                    return @unionInit(Value, @tagName(tag), try copy(arena, Payload, payload));
                },
            }
        },
        .pointer => |pointer| return copy_pointer(arena, Value, pointer, value),
        else => @compileError("cannot copy " ++ @typeName(Value)),
    }
}

fn copy_pointer(
    arena: std.mem.Allocator,
    comptime Value: type,
    comptime pointer: std.builtin.Type.Pointer,
    value: Value,
) error{OutOfMemory}!Value {
    if (@typeInfo(pointer.child) == .@"fn") {
        return value;
    }

    if (pointer.size != .slice) {
        @compileError("only slices are copied, not " ++ @typeName(Value));
    }

    const out = try arena.alloc(pointer.child, value.len);

    for (value, out) |item, *slot| {
        slot.* = try copy(arena, pointer.child, item);
    }

    return out;
}

test "a value is copied at every depth, nothing pointing back at its source" {
    const Node = struct {
        name: []const u8,
        tags: []const []const u8,
        weight: ?u32 = null,
    };
    var source_name = "first".*;
    var source_tag = "a".*;
    const tags = [_][]const u8{&source_tag};
    const nodes = [_]Node{.{
        .name = &source_name,
        .tags = &tags,
        .weight = 3,
    }};

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const copied = try copy(arena_state.allocator(), []const Node, &nodes);

    source_name[0] = 'X';
    source_tag[0] = 'X';

    try std.testing.expectEqualStrings("first", copied[0].name);
    try std.testing.expectEqualStrings("a", copied[0].tags[0]);
    try std.testing.expectEqual(@as(?u32, 3), copied[0].weight);
    try std.testing.expect(copied.ptr != &nodes);
}
