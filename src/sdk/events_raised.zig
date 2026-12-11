//! An event raised inside this process, on its way to its `after` hooks, the call's trail and
//! the queue. Its payload is a value (`Passed.laid`): laid by its type when core or a
//! compiled-in plugin emits it, or as an installed plugin handed it over. Every hook reads it
//! where it lies, into its own type; JSON is written only when it is kept in `job_queue` for
//! the `on` hooks (`events.zig`).
const std = @import("std");
const Passed = @import("sandboxed_plugins.zig").Passed;
const held = @import("../server/sandboxed_plugins/held.zig");

pub const Error = error{ OutOfMemory, Invalid };

pub const Raised = struct {
    operation_id: u64,
    name: []const u8,
    payload: Passed,
    /// What the payload names on the call's trail: its first field, when that is text. Null
    /// to read it from the payload when a trail keeps it.
    key: ?[]const u8 = null,
};

/// A typed payload as a value its hooks read where it lies: laid by its own type, or, for a
/// type that reads its own JSON in a way only it knows, as that JSON (`held.passed_of`).
pub fn passed_of(
    comptime Payload: type,
    arena: std.mem.Allocator,
    payload: *const Payload,
) Error!Passed {
    const passed = try held.passed_of(Payload, arena, payload);

    std.debug.assert(passed.bytes().len > 0);

    return passed;
}

/// One of the hook's own type read from a payload: from its layout, field by field by name.
pub fn read(comptime Shape: type, arena: std.mem.Allocator, payload: Passed) Error!Shape {
    std.debug.assert(payload.bytes().len > 0);

    return held.answer_of(Shape, arena, payload);
}

/// What a typed payload names: its first field, when that is text; empty otherwise.
pub fn key_of(payload: anytype) []const u8 {
    const Payload = @TypeOf(payload);
    const text: []const u8 = comptime if (first_text(Payload)) |field| field else "";

    if (comptime text.len == 0) {
        return "";
    }

    const named: []const u8 = @field(payload, text);

    std.debug.assert(named.len <= std.math.maxInt(u32));

    return named;
}

/// The name of `Payload`'s first field when it is text.
fn first_text(comptime Payload: type) ?[]const u8 {
    comptime {
        if (@typeInfo(Payload) != .@"struct") {
            return null;
        }

        const shape = @typeInfo(Payload).@"struct";

        if (shape.field_names.len == 0 or shape.field_types[0] != []const u8) {
            return null;
        }

        std.debug.assert(shape.field_names[0].len > 0);

        return shape.field_names[0];
    }
}

/// What a raised event names on the trail: the key it came with, else its payload's first
/// field, read where the value lies, when that is text.
pub fn key_or_read(arena: std.mem.Allocator, raised: Raised) []const u8 {
    std.debug.assert(raised.name.len > 0);

    if (raised.key) |key| {
        return key;
    }

    const piece = switch (raised.payload) {
        .laid => |laid| laid,
        // A payload that crosses as its own JSON comes from a typed emit, which names its key.
        .json => return "",
    };
    // Dropped error: the trail keeps the event without its key; the event goes on.
    const tree = held.tree_of(arena, piece) catch |err| {
        std.log.warn("events: {s}'s key not read: {t}", .{ raised.name, err });

        return "";
    };

    if (tree != .object or tree.object.count() == 0) {
        return "";
    }

    return switch (tree.object.values()[0]) {
        .string => |text| text,
        else => "",
    };
}

/// A raised payload as the JSON `job_queue` keeps for the `on` hooks.
pub fn stored_json(arena: std.mem.Allocator, payload: Passed) Error![]const u8 {
    std.debug.assert(payload.bytes().len > 0);

    return switch (payload) {
        .json => |text| text,
        // JSON at the edge: kept in `job_queue` for the `on` hooks the queue worker runs.
        .laid => |piece| held.json_of(arena, piece, .answer),
    };
}

test "a typed payload names its first text field; another names nothing" {
    const Named = struct {
        user: []const u8,
        count: u32 = 0,
    };
    const Counted = struct {
        count: u32,
    };

    try std.testing.expectEqualStrings("u_1", key_of(Named{
        .user = "u_1",
    }));
    try std.testing.expectEqualStrings("", key_of(Counted{
        .count = 1,
    }));
}

test "a laid payload is read back into a hook's own type, and named on the trail" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Moved = struct {
        record: []const u8,
        to: []const u8,
    };
    const Heard = struct {
        to: []const u8,
    };
    const moved: Moved = .{
        .record = "r_1",
        .to = "published",
    };
    const payload = try passed_of(Moved, arena, &moved);

    try std.testing.expect(payload == .laid);

    const heard = try read(Heard, arena, payload);

    try std.testing.expectEqualStrings("published", heard.to);
    try std.testing.expectEqualStrings("r_1", key_or_read(arena, .{
        .operation_id = 1,
        .name = "post.transitioned",
        .payload = payload,
    }));
}
