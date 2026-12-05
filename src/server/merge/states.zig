//! Every unit state merge has read or made, kept once by hash in the copy's own database
//! (`merge_states`): what a change, a review or a write names a unit's state by. The empty
//! hash is a unit that is not there.
const std = @import("std");
const publr = @import("../../publr/root.zig");

const Database = publr.Host.Database;

/// A state kept under its hash, once. Empty stays empty.
pub fn keep(connection: Database, hash: []const u8, state: []const u8) !void {
    std.debug.assert(state.len == 0 or hash.len > 0);

    if (state.len == 0) {
        return;
    }

    var insert = try connection.prepare("INSERT INTO merge_states (hash, state) VALUES (?1, ?2) " ++
        "ON CONFLICT DO NOTHING", .{});
    defer insert.finalize();

    try insert.bind_text(1, hash);
    try insert.bind_text(2, state);
    try insert.exec();
}

/// The state kept under `hash`; empty for the empty hash.
pub fn state_of(connection: Database, arena: std.mem.Allocator, hash: []const u8) ![]const u8 {
    if (hash.len == 0) {
        return "";
    }

    var select = try connection.prepare("SELECT state FROM merge_states WHERE hash = ?1", .{});
    defer select.finalize();

    try select.bind_text(1, hash);

    if (!try select.step()) {
        return error.MissingState;
    }

    const Row = struct {
        state: []const u8,
    };
    const row = try select.read(Row, arena);

    std.debug.assert(row.state.len > 0);

    return row.state;
}
