//! The state the last merge written here left each unit in (`merge_held`): one this copy moves
//! on from. Another copy still holding it has changed nothing since, so only this one has. A
//! merge taken back forgets it: the copy no longer goes on from there.
const std = @import("std");
const publr = @import("../../publr/root.zig");
const files = @import("files.zig");

const Database = publr.Host.Database;

/// What a write says made it (`merge.write`'s `source`) when it moves the copy on; any other
/// takes something back.
pub const onward = [_][]const u8{ "merge", "promote" };

pub fn moves_on(source: []const u8) bool {
    comptime std.debug.assert(onward.len > 0);

    for (onward) |each| {
        if (std.mem.eql(u8, each, source)) {
            return true;
        }
    }

    return false;
}

/// `unit` is in the state under `hash` by a merge; a unit removed (the empty hash) is in none.
pub fn set(connection: Database, unit: []const u8, hash: []const u8) !void {
    std.debug.assert(unit.len > 0);

    if (hash.len == 0) {
        return forget(connection, unit);
    }

    std.debug.assert(hash.len == files.hash_len);

    try connection.exec("INSERT INTO merge_held (unit, hash) VALUES (?, ?) " ++
        "ON CONFLICT (unit) DO UPDATE SET hash = excluded.hash", .{ unit, hash });
}

pub fn forget(connection: Database, unit: []const u8) !void {
    std.debug.assert(unit.len > 0);

    try connection.exec("DELETE FROM merge_held WHERE unit = ?", .{unit});
}

/// The copy's base is made anew: what it moved on from before then no longer counts.
pub fn forget_all(connection: Database) !void {
    std.debug.assert(connection.in_transaction());

    try connection.exec("DELETE FROM merge_held", .{});
}

/// Whether the last merge in the copy `connection` opens left `unit` under `hash`; false in one
/// last opened by a Publr that kept none.
pub fn is(connection: Database, unit: []const u8, hash: []const u8) !bool {
    std.debug.assert(unit.len > 0);

    if (hash.len == 0 or !try kept_there(connection)) {
        return false;
    }

    var select = try connection.prepare(
        "SELECT 1 FROM merge_held WHERE unit = ?1 AND hash = ?2",
        .{},
    );
    defer select.finalize();

    try select.bind_text(1, unit);
    try select.bind_text(2, hash);

    return select.step();
}

/// A branch is opened to be read without being migrated: it may be an older release's.
fn kept_there(connection: Database) !bool {
    var select = try connection.prepare(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'merge_held'",
        .{},
    );
    defer select.finalize();

    const found = try select.step();

    if (found) {
        std.debug.assert(!try select.step());
    }

    return found;
}

test "a merge and a promotion move a copy on; a rollback, a revert or another takes back" {
    try std.testing.expect(moves_on("merge"));
    try std.testing.expect(moves_on("promote"));
    try std.testing.expect(!moves_on("rollback"));
    try std.testing.expect(!moves_on("revert"));
    try std.testing.expect(!moves_on(""));
}
