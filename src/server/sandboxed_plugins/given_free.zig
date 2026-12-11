//! A value a plugin handed over (`given.zig`) as a value whose shape comes with the data
//! (`publr/free_value.zig`), and read from one into one of core's own types: where one side
//! is shapeless (a free value, a union) and the other is not. No text is written or parsed.
const std = @import("std");
const free_json = @import("../../sdk/free_json.zig");
const free_read = @import("../../publr/free_read.zig");
const free_value = @import("../../publr/free_value.zig");
const given_module = @import("given.zig");
const given_tree = @import("given_tree.zig");

const Given = given_module.Given;

pub const Error = given_module.Error;

/// The value of `node` at `bytes` as a free value, in the arena of `given`: a free one as
/// its own bytes, any other built from the tree it stands for.
pub fn of(
    given: *Given,
    node: u32,
    bytes: []const u8,
    absent: given_module.Absent,
) Error!free_value.Value {
    std.debug.assert(bytes.len >= given.described.span(node));

    if (given.described.nodes[node].kind == .free) {
        return .{
            .bytes = try given.free(bytes),
        };
    }

    const tree = try given_tree.of(given, node, bytes, absent);

    return free_json.from_tree(given.arena, tree);
}

/// The value of `node` at `bytes` read as a `Shape` through the free value it stands for:
/// fields by their names, one the value lacks at its default. A field `Shape` does not have
/// is refused at the top unless `ignore_unknown`.
pub fn read(
    comptime Shape: type,
    given: *Given,
    node: u32,
    bytes: []const u8,
    absent: given_module.Absent,
    ignore_unknown: bool,
) Error!Shape {
    const value = try of(given, node, bytes, absent);

    std.debug.assert(value.bytes.len > 0);

    if (!ignore_unknown and !known_fields(Shape, value)) {
        return error.Invalid;
    }

    return free_read.as(Shape, given.arena, value);
}

/// Whether every key of `value`, when it is a map read into a struct, is one of its fields.
fn known_fields(comptime Shape: type, value: free_value.Value) bool {
    std.debug.assert(value.bytes.len > 0);

    if (comptime @typeInfo(Shape) != .@"struct") {
        return true;
    }

    if (value.kind() != .map) {
        return true;
    }

    var walk = value.entries();

    entries: while (walk.next()) |entry| {
        inline for (comptime std.meta.fieldNames(Shape)) |name| {
            if (std.mem.eql(u8, entry.key, name)) {
                continue :entries;
            }
        }

        return false;
    }

    return true;
}

test "a value a plugin handed over reads into core's type through its free value" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const shape_wire = @import("../../sdk/plugin/shape_wire.zig");
    const described_module = @import("described.zig");
    const Sent = struct {
        count: u16,
        on: bool,
    };
    const Core = struct {
        count: u64,
        on: bool = false,
        limit: u32 = 3,
    };
    const sent: Sent = .{
        .count = 4,
        .on = true,
    };
    const described = try described_module.parse(arena, comptime shape_wire.describe(Sent));
    var given: Given = .{
        .described = &described,
        .memory = .{
            .block = .{
                .base = 64,
                .bytes = std.mem.asBytes(&sent),
            },
        },
        .arena = arena,
    };
    const window = try given.window(0, 64);
    const core = try read(Core, &given, 0, window, .left_out, false);

    try std.testing.expectEqual(@as(u64, 4), core.count);
    try std.testing.expect(core.on);
    try std.testing.expectEqual(@as(u32, 3), core.limit);

    const Narrow = struct {
        count: u64,
    };

    try std.testing.expectError(error.Invalid, read(Narrow, &given, 0, window, .left_out, false));
    try std.testing.expectEqual(
        @as(u64, 4),
        (try read(Narrow, &given, 0, window, .left_out, true)).count,
    );
}
