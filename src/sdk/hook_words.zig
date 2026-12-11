//! A hook in its own words: a plugin hooking another's operation names only the fields it
//! uses (`publr.remote.operation`), so a compiled-in hook gets the operation's value read
//! into its type, as an installed one gets it through JSON, and what a `before` hook changed
//! laid back over the input, the fields it left out kept.
const std = @import("std");
const json_module = @import("../lib/json.zig");
const merged_tree = @import("../server/sandboxed_plugins/merged_tree.zig");
const held = @import("../server/sandboxed_plugins/held.zig");
const Laid = @import("../publr/operation/json.zig").Laid;

pub const Error = error{ OutOfMemory, Invalid };

/// `value` read into the hook's own type: fields it does not name are dropped.
pub fn own(comptime Own: type, arena: std.mem.Allocator, value: anytype) Error!Own {
    comptime std.debug.assert(@typeInfo(Own) == .@"struct");

    // Built as a value and read by the hook's fields where both types are described; else
    // handed across as a tree. No text between either way.
    if (comptime held.describable(Own) and held.describable(@TypeOf(value))) {
        const made = try laid_of(arena, value);

        return made.as(Own, arena) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Invalid,
        };
    }

    const trees = @import("trees.zig");

    return trees.read(Own, arena, try trees.of(arena, value), true);
}

/// `original` with what the hook wrote in its own words laid over it.
pub fn laid_over(
    comptime Value: type,
    arena: std.mem.Allocator,
    original: Value,
    written: anytype,
) Error!Value {
    comptime std.debug.assert(@typeInfo(Value) == .@"struct");

    var target = try value_of(arena, original);
    const changed = try value_of(arena, written);

    merged_tree.overlay(arena, &target, changed) catch return error.OutOfMemory;

    std.debug.assert(target != .null);

    return std.json.parseFromValueLeaky(Value, arena, target, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Invalid,
    };
}

fn value_of(arena: std.mem.Allocator, value: anytype) Error!std.json.Value {
    if (comptime held.describable(@TypeOf(value))) {
        const made = try laid_of(arena, value);

        std.debug.assert(made.bytes.len > 0);

        return made.tree(arena);
    }

    return @import("trees.zig").of(arena, value);
}

/// `value` as a value whose shape comes with it.
fn laid_of(arena: std.mem.Allocator, value: anytype) Error!Laid {
    const made = Laid.of(arena, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Invalid,
    };

    std.debug.assert(made.bytes.len > 0);

    return made;
}

const Order = struct {
    id: []const u8,
    total: i64,
    note: []const u8 = "",
    lines: []const Line = &.{},

    const Line = struct {
        sku: []const u8,
        quantity: u32,
    };
};

const OwnOrder = struct {
    note: []const u8 = "",
};

test "a hook reads an operation in its own words and its change is laid over the rest" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const order: Order = .{
        .id = "o1",
        .total = 1200,
        .note = "ring twice",
        .lines = &.{.{
            .sku = "TEA",
            .quantity = 2,
        }},
    };

    var mine = try own(OwnOrder, arena, order);

    try std.testing.expectEqualStrings("ring twice", mine.note);

    mine.note = "leave at the door";

    const after = try laid_over(Order, arena, order, mine);

    try std.testing.expectEqualStrings("leave at the door", after.note);
    try std.testing.expectEqualStrings("o1", after.id);
    try std.testing.expectEqual(@as(i64, 1200), after.total);
    try std.testing.expectEqual(@as(u32, 2), after.lines[0].quantity);
}
