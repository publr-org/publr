//! How far the work on a branch has come, read from the branch's own database: how many
//! writes changed the site since it was made (each a change its review lists, as `work.zig`
//! counts them: an activity entry that names a unit) and when the newest was.
const std = @import("std");
const publr = @import("../../publr/root.zig");

const Database = publr.Host.Database;

pub const Progress = struct {
    /// Writes that changed the site since the branch was made.
    changes: u32,
    /// The newest of them, in milliseconds; 0 for none.
    last_ms: i64,
};

/// The branch's progress since `since_ms`, when it was made.
pub fn of(connection: Database, arena: std.mem.Allocator, since_ms: i64) !Progress {
    std.debug.assert(since_ms >= 0);

    var select = try connection.prepare(
        "SELECT count(*) AS changes, coalesce(max(at), 0) AS last_ms FROM activity " ++
            "WHERE at >= ?1 AND json_valid(units) AND json_array_length(units) > 0",
        .{since_ms},
    );
    defer select.finalize();

    const found = try select.step();

    std.debug.assert(found);

    const row = try select.read(struct {
        changes: i64,
        last_ms: i64,
    }, arena);

    std.debug.assert(row.changes >= 0);

    return .{
        .changes = @intCast(@min(row.changes, std.math.maxInt(u32))),
        .last_ms = row.last_ms,
    };
}
