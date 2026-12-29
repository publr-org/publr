//! What the copy a branch merges into wrote since the branch was made, followed in the
//! branch's kept diff (`kept.zig`): a unit the branch touched and the live site wrote too has
//! its row merged again, its `ours` the live site's now, so the review shows a change both
//! made as the conflict it is and accepting writes what merges. The copy's activity names the
//! units each write touched (`activity_units`); the branch keeps how far it has followed
//! (`merge_seen`), so each look reads only what was written since.
const std = @import("std");
const publr = @import("../../publr/root.zig");
const units = @import("units.zig");
const compare = @import("compare.zig");
const engine = @import("engine.zig");
const kept = @import("kept.zig");

const Database = publr.Host.Database;
const Here = engine.Here;
const Unit = units.Unit;

/// How far the branch has followed the copy it merges into: the newest write whose units are
/// merged again, and the last of its units; the branch's start when none yet.
const Seen = struct {
    activity: i64,
    unit: []const u8,
};

fn seen_of(branch: Database, arena: std.mem.Allocator, start: i64) !Seen {
    std.debug.assert(start >= 0);

    var select = try branch.prepare("SELECT activity, unit FROM merge_seen WHERE id = 1", .{});
    defer select.finalize();

    if (!try select.step()) {
        return .{
            .activity = start,
            .unit = "",
        };
    }

    const row = try select.read(Seen, arena);

    if (row.activity < start) {
        return .{
            .activity = start,
            .unit = "",
        };
    }

    return row;
}

fn put_seen(branch: Database, seen: Seen) !void {
    std.debug.assert(seen.activity >= 0);

    var insert = try branch.prepare(
        "INSERT INTO merge_seen (id, activity, unit) VALUES (1, ?1, ?2) ON CONFLICT (id) " ++
            "DO UPDATE SET activity = ?1, unit = ?2",
        .{},
    );
    defer insert.finalize();

    try insert.bind_int(1, seen.activity);
    try insert.bind_text(2, seen.unit);
    try insert.exec();
}

/// The units the copy wrote past what was seen, each once, by its newest write, in that
/// order (a unit by name within one write: a merge writes thousands in one).
const written_sql = "SELECT unit, max(activity) AS written FROM activity_units " ++
    "WHERE activity >= ?1 GROUP BY unit HAVING written > ?1 OR (written = ?1 AND unit > ?2) " ++
    "ORDER BY written, unit";

const Written = struct {
    unit: []const u8,
    written: i64,
};

/// Whether the branch has a row for `unit` that merging moves: what the copy's write may
/// have changed. Its row's activity, to keep it merged as of the branch's same write.
fn row_of(branch: Database, unit: []const u8) !?i64 {
    std.debug.assert(unit.len > 0);

    var select = try branch.prepare(
        "SELECT activity FROM merge_diff WHERE unit = ?1 AND change != 'skipped'",
        .{},
    );
    defer select.finalize();

    try select.bind_text(1, unit);

    if (!try select.step()) {
        return null;
    }

    return select.read_int();
}

/// How many of the units the branch touched the copy wrote since the branch last followed
/// it: the review is not whole until they are merged again. Reads only.
pub fn waiting(into: Database, branch: Database, arena: std.mem.Allocator, start: i64) !u32 {
    std.debug.assert(start >= 0);

    const seen = try seen_of(branch, arena, start);
    var select = try into.prepare(written_sql, .{});
    defer select.finalize();

    try select.bind_int(1, seen.activity);
    try select.bind_text(2, seen.unit);

    var count: u32 = 0;

    while (try select.step()) {
        const one = try select.read(Written, arena);

        if (try row_of(branch, one.unit) != null) {
            count += 1;
        }
    }

    return count;
}

/// Up to `max` of the branch's units the copy wrote since, merged again, each in a step of
/// its own, and how far it followed kept. `here` is the process's; `copies` the branch's
/// base, the branch and the copy it merges into.
pub fn follow(here: Here, copies: compare.Copies, start: i64, max: u32) !void {
    std.debug.assert(start >= 0);
    std.debug.assert(max > 0);

    const branch = copies.to.database;
    const arena = here.ctx.arena();
    var seen = try seen_of(branch, arena, start);
    var merged: u32 = 0;
    var select = try copies.into.database.prepare(written_sql, .{});
    defer select.finalize();

    try select.bind_int(1, seen.activity);
    try select.bind_text(2, seen.unit);

    while (merged < max and try select.step()) {
        var step = here.ctx.scope();
        defer step.end();

        const scoped = here.in_step(&step);
        const one = try select.read(Written, scoped.transient());

        seen = .{
            .activity = one.written,
            .unit = try arena.dupe(u8, one.unit),
        };

        const activity = try row_of(branch, one.unit) orelse continue;
        const unit = Unit.parse(one.unit) orelse continue;

        try kept.merged_into(scoped, copies, branch, unit, one.unit, activity);
        merged += 1;
    }

    try put_seen(branch, seen);
}
