//! Many records' or terms' states captured at once, as a write over many of them needs: one
//! `project.get` for all of them, where one unit at a time would ask once per unit.
const std = @import("std");
const publr = @import("../../publr/root.zig");
const rows = @import("rows.zig");
const units = @import("units.zig");

const Kind = units.Kind;

/// Units one capture takes: what a part of a write over many holds.
pub const keys_max: u32 = rows.ids_max;

/// Each key's state, in the order of `keys`; empty for one that is not there.
pub fn capture_many(
    arena: std.mem.Allocator,
    ctx: *publr.Ctx,
    kind: Kind,
    keys: []const []const u8,
) ![]const []const u8 {
    std.debug.assert(kind == .record or kind == .term);
    std.debug.assert(keys.len > 0 and keys.len <= keys_max);

    const tables = rows.tables_of(kind);
    const found = try rows.read_many(ctx, arena, kind, keys);
    const states = try arena.alloc([]const u8, keys.len);

    for (states, found) |*state, table_rows| {
        state.* = try units.state_of(arena, tables, table_rows, &.{});
    }

    return states;
}
