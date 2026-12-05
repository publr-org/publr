//! How a person settled a merge's conflicts, kept in the copy merged into until the merge
//! is made: one row per conflicting part, with the two states it was settled against. A
//! row whose unit has changed on either side since no longer fits and is dropped, putting
//! the unit back among those to settle.
const std = @import("std");
const publr = @import("../../publr/root.zig");

const Database = publr.Host.Database;

/// One part settled: `take` is `ours`, `theirs` or `values`, `chosen` the values' JSON.
pub const Row = struct {
    unit: []const u8,
    part: []const u8,
    take: []const u8,
    chosen: []const u8,
    ours: []const u8,
    theirs: []const u8,
};

const rows_max: u32 = 100_000;

pub fn of_branch(connection: Database, arena: std.mem.Allocator, branch: []const u8) ![]const Row {
    std.debug.assert(branch.len > 0);

    var select = try connection.prepare("SELECT unit, part, take, chosen, ours, theirs " ++
        "FROM merge_resolutions WHERE branch = ?1 ORDER BY unit, part", .{});
    defer select.finalize();

    try select.bind_text(1, branch);

    var found: std.ArrayList(Row) = .empty;

    while (try select.step()) {
        if (found.items.len == rows_max) {
            return error.TooManyResolutions;
        }

        try found.append(arena, try select.read(Row, arena));
    }

    return found.items;
}

/// A unit's parts settled anew: what was kept for it replaced.
pub fn put(
    connection: Database,
    branch: []const u8,
    rows: []const Row,
    at: i64,
    by: ?[]const u8,
) !void {
    std.debug.assert(branch.len > 0);
    std.debug.assert(rows.len > 0);

    try drop_unit(connection, branch, rows[0].unit);

    var insert = try connection.prepare("INSERT INTO merge_resolutions (branch, unit, part, " ++
        "take, chosen, ours, theirs, at, by) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)", .{});
    defer insert.finalize();

    for (rows) |row| {
        std.debug.assert(std.mem.eql(u8, row.unit, rows[0].unit));

        insert.reset();
        try insert.bind_text(1, branch);
        try insert.bind_text(2, row.unit);
        try insert.bind_text(3, row.part);
        try insert.bind_text(4, row.take);
        try insert.bind_text(5, row.chosen);
        try insert.bind_text(6, row.ours);
        try insert.bind_text(7, row.theirs);
        try insert.bind_int(8, at);
        try insert.bind_optional_text(9, by);
        try insert.exec();
    }
}

pub fn drop_unit(connection: Database, branch: []const u8, unit: []const u8) !void {
    std.debug.assert(branch.len > 0 and unit.len > 0);

    var delete = try connection.prepare("DELETE FROM merge_resolutions WHERE branch = ?1 " ++
        "AND unit = ?2", .{});
    defer delete.finalize();

    try delete.bind_text(1, branch);
    try delete.bind_text(2, unit);
    try delete.exec();
}

/// Everything kept for a branch dropped: it was merged.
pub fn drop_branch(connection: Database, branch: []const u8) !void {
    std.debug.assert(branch.len > 0);

    var delete = try connection.prepare("DELETE FROM merge_resolutions WHERE branch = ?1", .{});
    defer delete.finalize();

    try delete.bind_text(1, branch);
    try delete.exec();
}
