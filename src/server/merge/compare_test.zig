//! Which state a merge takes both sides to have started from: a branch merged in both copies
//! is no conflict, and a merge taken back never hides what the branch changed.
const std = @import("std");
const publr = @import("../../publr/root.zig");
const compare = @import("compare.zig");
const engine = @import("engine.zig");
const held = @import("held.zig");
const units = @import("units.zig");
const merge = @import("three_way.zig");

const Database = publr.Host.Database;
const name = "app:www";
const unit: units.Unit = .{
    .kind = .app,
    .key = "www",
};
const starter = "{\"rows\":{},\"files\":{\"apps/www/a\":\"1\",\"apps/www/b\":\"1\"}}";
const merged = "{\"rows\":{},\"files\":{\"apps/www/a\":\"2\",\"apps/www/b\":\"2\"}}";
const later = "{\"rows\":{},\"files\":{\"apps/www/a\":\"3\",\"apps/www/b\":\"2\"}}";
/// One file changed on, the other as the starter has it.
const half_undone = "{\"rows\":{},\"files\":{\"apps/www/a\":\"3\",\"apps/www/b\":\"1\"}}";

/// Three copies' databases: the base, the branch and the live site.
const Copies = struct {
    arena_state: std.heap.ArenaAllocator,
    scratch: std.testing.TmpDir,
    site: publr.testing.Site,
    databases: compare.Databases,

    fn init(copies: *Copies) !void {
        copies.arena_state = .init(std.testing.allocator);
        errdefer copies.arena_state.deinit();
        copies.scratch = std.testing.tmpDir(.{});
        errdefer copies.scratch.cleanup();

        const arena = copies.arena_state.allocator();
        const folder = try copies.scratch.dir.realPathFileAlloc(std.testing.io, ".", arena);

        try copies.site.init();
        errdefer copies.site.deinit();

        var opened: [3]Database = undefined;

        for ([_][]const u8{ "base.db", "work.db", "live.db" }, &opened) |file, *database| {
            const path = try std.fs.path.joinZ(arena, &.{ folder, file });

            database.* = try copies.site.new_database(arena, path);
        }

        copies.databases = .{
            .from = opened[0],
            .to = opened[1],
            .into = opened[2],
        };
        std.debug.assert(!opened[2].in_transaction());
    }

    fn deinit(copies: *Copies) void {
        const arena = copies.arena_state.allocator();

        std.debug.assert(!copies.databases.into.in_transaction());

        for ([_]Database{
            copies.databases.from,
            copies.databases.to,
            copies.databases.into,
        }) |database| {
            database.close(arena);
        }

        copies.site.deinit();
        copies.scratch.cleanup();
        copies.arena_state.deinit();
    }

    /// A write in `database` that left the unit in `state`, made by `source`.
    fn written(copies: *Copies, database: Database, source: []const u8, state: []const u8) !void {
        const arena = copies.arena_state.allocator();
        const hash = try units.hash_of(arena, state);
        var plan: engine.Plan = .{};

        std.debug.assert(source.len > 0);

        try plan.units.put(arena, name, hash);
        try plan.hold(database, source, &.{});
    }

    fn expect_base(copies: *Copies, ours: []const u8, theirs: []const u8, base: []const u8) !void {
        const arena = copies.arena_state.allocator();
        const found = try compare.common_base(arena, copies.databases, unit, .{
            .base = starter,
            .ours = ours,
            .theirs = theirs,
        });

        try std.testing.expectEqualStrings(base, found);
    }
};

test "a branch merged in both copies is where the one that went on started" {
    var copies: Copies = undefined;
    try copies.init();
    defer copies.deinit();
    const arena = copies.arena_state.allocator();
    const work = copies.databases.to;

    // Both changed the starter, each its own way: a conflict.
    try copies.expect_base(merged, later, starter);

    const apart = try merge.three_way(arena, .app, starter, merged, later);

    try std.testing.expectEqual(@as(usize, 1), apart.conflicts.len);

    // Merged in both, and only the work went on from it.
    try copies.written(work, "merge", merged);
    try copies.written(copies.databases.into, "merge", merged);
    try copies.expect_base(merged, later, merged);

    const joined = try merge.three_way(arena, .app, merged, merged, later);

    try std.testing.expectEqual(@as(usize, 0), joined.conflicts.len);
    try std.testing.expectEqualStrings(later, joined.state);

    // What went on here stays.
    try copies.expect_base(later, merged, merged);

    // Each went on from the other's: neither came last.
    try copies.written(copies.databases.into, "merge", later);
    try copies.expect_base(merged, later, starter);

    // A branch an earlier Publr opened last keeps none.
    try held.forget(copies.databases.into, name);
    try copies.expect_base(merged, later, merged);
    try work.run("DROP TABLE merge_held");
    try copies.expect_base(merged, later, starter);
}

test "a merge undone and then edited over is a conflict with the branch" {
    var copies: Copies = undefined;
    try copies.init();
    defer copies.deinit();
    const arena = copies.arena_state.allocator();
    const live = copies.databases.into;

    for ([_][]const u8{ "rollback", "revert" }) |undo| {
        try copies.written(live, "merge", merged);
        try copies.expect_base(later, merged, merged);

        // Over several merges in one step, or to a state it never had: all the same.
        try copies.written(live, undo, starter);
        try copies.expect_base(later, merged, starter);
    }

    const clash = try merge.three_way(arena, .app, starter, later, merged);

    try std.testing.expectEqual(@as(usize, 1), clash.conflicts.len);
    try std.testing.expectEqualStrings("file:apps/www/a", clash.conflicts[0]);
}

test "a merge undone and then promoted is held again" {
    var copies: Copies = undefined;
    try copies.init();
    defer copies.deinit();
    const live = copies.databases.into;

    try copies.written(live, "merge", merged);
    try copies.written(live, "rollback", starter);
    try copies.expect_base(later, merged, starter);
    try copies.written(live, "promote", merged);
    try copies.expect_base(later, merged, merged);
}

test "a branch made after a merge conflicts with that merge's return" {
    var copies: Copies = undefined;
    try copies.init();
    defer copies.deinit();

    // The branch and its base were copied with what production had merged by then; production
    // went back to it since, and the branch went on from what came after.
    try copies.written(copies.databases.from, "merge", merged);
    try copies.written(copies.databases.to, "merge", merged);
    try copies.expect_base(merged, later, starter);
}

test "a part a person set back here is the branch's change again, never dropped" {
    var copies: Copies = undefined;
    try copies.init();
    defer copies.deinit();
    const arena = copies.arena_state.allocator();

    try copies.written(copies.databases.into, "merge", merged);
    try copies.expect_base(later, merged, merged);
    try copies.expect_base(half_undone, merged, starter);

    const clash = try merge.three_way(arena, .app, starter, half_undone, merged);

    try std.testing.expectEqual(@as(usize, 1), clash.conflicts.len);

    // Set back by hand, then another branch merged: the last merge is what counts.
    try copies.written(copies.databases.into, "merge", half_undone);
    try copies.expect_base(later, merged, starter);
}

test "a unit a merge removed is held in no state" {
    var copies: Copies = undefined;
    try copies.init();
    defer copies.deinit();
    const arena = copies.arena_state.allocator();
    const live = copies.databases.into;
    const hash = try units.hash_of(arena, merged);

    try copies.written(live, "merge", merged);
    try std.testing.expect(try held.is(live, name, hash));
    try copies.written(live, "merge", "");
    try std.testing.expect(!try held.is(live, name, hash));
    try std.testing.expect(!try held.is(live, name, ""));
}
