const std = @import("std");
const db = @import("../../lib/db.zig");
const auth = @import("../../lib/auth.zig");
const settings = @import("../../store/settings.zig");
const gate = @import("../gate.zig");

const now_ms: i64 = 1_760_000_000_000;

/// A site in a scratch folder: its database open, the auth state the probes sign in with.
const Site = struct {
    scratch: std.testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,
    db_path: [:0]const u8,
    runtime: db.Runtime,
    connection: db.Db,
    auth: auth.State,

    fn init(site: *Site) !void {
        std.debug.assert(now_ms > 0);

        site.scratch = std.testing.tmpDir(.{});
        site.arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);

        const arena = site.arena_state.allocator();

        try site.scratch.dir.createDirPath(std.testing.io, "data");
        site.root = try site.scratch.dir.realPathFileAlloc(std.testing.io, ".", arena);
        site.db_path = try std.fs.path.joinZ(arena, &.{ site.root, "data", "publr.db" });
        site.runtime = try db.Runtime.init(.{});
        site.connection = try db.open(&site.runtime, site.db_path);
        try site.auth.init(std.testing.allocator, std.testing.io, .{
            .params = auth.password.params_test,
        });
    }

    fn deinit(site: *Site) void {
        std.debug.assert(site.root.len > 0);

        site.auth.deinit();
        site.connection.close();
        site.runtime.deinit();
        site.arena_state.deinit();
        site.scratch.cleanup();
    }

    fn open(site: *Site, release_name: []const u8) !gate.Outcome {
        std.debug.assert(release_name.len > 0);

        return gate.open(
            &site.connection,
            std.testing.io,
            std.testing.allocator,
            &site.runtime,
            &site.auth,
            site.db_path,
            release_name,
            now_ms,
            .{
                .project_dir = site.root,
            },
        );
    }

    fn release(site: *Site) !?[]const u8 {
        std.debug.assert(site.root.len > 0);

        return settings.get(&site.connection, site.arena_state.allocator(), gate.release_key);
    }

    fn backups(site: *Site) !u64 {
        std.debug.assert(site.root.len > 0);

        const arena = site.arena_state.allocator();
        const place = try gate.backup.Site.of(std.testing.io, arena, site.db_path, site.root);

        return (try gate.backup.list(place, arena)).len;
    }
};

test "a new database is made, then opened unchanged by the same release" {
    var site: Site = undefined;
    try site.init();
    defer site.deinit();

    try std.testing.expectEqual(gate.Outcome.fresh, try site.open("0.3.0"));
    try std.testing.expectEqual(gate.Outcome.unchanged, try site.open("0.3.0"));
    try std.testing.expectEqual(@as(u64, 0), try site.backups());
}

test "another release opening it backs the site up first and records itself" {
    var site: Site = undefined;
    try site.init();
    defer site.deinit();

    _ = try site.open("0.3.0");

    try std.testing.expectEqual(gate.Outcome.updated, try site.open("0.3.1"));
    try std.testing.expectEqual(@as(u64, 1), try site.backups());

    const release = try site.release();

    try std.testing.expectEqualStrings("0.3.1", release.?);
    try std.testing.expectEqual(gate.Outcome.unchanged, try site.open("0.3.1"));

    var updated = try site.connection.prepare(
        "SELECT input FROM activity WHERE operation = 'publr.updated'",
    );
    defer updated.finalize();

    try std.testing.expect(try updated.step());

    const Row = struct {
        input: []const u8,
    };
    const row = try updated.read(Row, site.arena_state.allocator());

    try std.testing.expectEqualStrings("{\"from\":\"0.3.0\",\"to\":\"0.3.1\"}", row.input);
}

test "core's migrations from before the baseline are neither run nor unknown, and kept" {
    var site: Site = undefined;
    try site.init();
    defer site.deinit();

    _ = try site.open("0.7.4");

    // What the releases before the baseline recorded on a database they made.
    try site.connection.exec(
        "INSERT INTO migrations VALUES ('publr', '0.3.0', 'a', 0, 1), " ++
            "('publr', '0.4.0', 'b', 0, 1)",
    );

    const arena = site.arena_state.allocator();
    const found = try gate.status(&site.connection, &site.runtime, arena);

    try std.testing.expect(!found.plan.changes());
    try std.testing.expect(!found.refused());
    try std.testing.expectEqual(gate.Outcome.updated, try site.open(db.migrations.baseline));
    try std.testing.expectEqual(gate.Outcome.unchanged, try site.open(db.migrations.baseline));

    const Row = struct {
        count: i64,
    };
    var kept = try site.connection.prepare("SELECT count(*) AS count FROM migrations");
    defer kept.finalize();

    try std.testing.expect(try kept.step());
    // The two kept, beside the rows of core's own migrations since the baseline.
    const recorded: i64 = 2 + @as(i64, @intCast(db.migrations.core.len));

    try std.testing.expectEqual(recorded, (try kept.read(Row, arena)).count);
}

test "a column this release needs and no migration made is refused, nothing changed" {
    var site: Site = undefined;
    try site.init();
    defer site.deinit();

    _ = try site.open("0.3.0");

    try site.connection.exec("ALTER TABLE views DROP COLUMN query");

    try std.testing.expectError(error.DatabaseRefused, site.open("0.3.1"));

    const release = try site.release();

    try std.testing.expectEqualStrings("0.3.0", release.?);
}

test "a database a newer release migrated one-way is refused" {
    var site: Site = undefined;
    try site.init();
    defer site.deinit();

    _ = try site.open("0.3.0");

    try site.connection.exec(
        "INSERT INTO migrations VALUES ('publr', '9.0.0', 'abc', 1, 1); " ++
            "UPDATE settings SET value = '9.0.0' WHERE key = 'publr.release'",
    );

    try std.testing.expectError(error.DatabaseRefused, site.open("0.3.0"));

    try site.connection.exec("UPDATE migrations SET one_way = 0");

    try std.testing.expectEqual(gate.Outcome.updated, try site.open("0.3.0"));
}

test "a table a release added is made without a migration" {
    var site: Site = undefined;
    try site.init();
    defer site.deinit();

    _ = try site.open("0.3.0");

    try site.connection.exec("DROP TABLE secrets");

    try std.testing.expectEqual(gate.Outcome.updated, try site.open("0.3.0"));
    try std.testing.expect(try db.schema.has_table(&site.connection, "secrets"));
}

test "a migration a release recorded as unreleased is recorded by its name, and runs no more" {
    var site: Site = undefined;
    try site.init();
    defer site.deinit();

    // The last released migration; the one being written, when there is one, after it.
    const writing = std.mem.eql(
        u8,
        db.migrations.core[db.migrations.core.len - 1].name,
        db.migration.unreleased,
    );
    const released = db.migrations.core[db.migrations.core.len - 1 - @intFromBool(writing)];

    _ = try site.open("0.8.0");

    // What release 0.8.0 recorded: its own migration, with its text, named `unreleased`, and
    // nothing of the one being written now.
    try site.connection.exec("DELETE FROM migrations WHERE name = 'unreleased'");

    var rename = try site.connection.prepare(
        "UPDATE migrations SET name = 'unreleased' WHERE source = 'publr' AND name = ?1",
    );
    defer rename.finalize();

    try rename.bind_text(1, released.name);
    try rename.exec();

    const arena = site.arena_state.allocator();
    const found = try gate.status(&site.connection, &site.runtime, arena);

    // While one is being written, the row is that one's, changed: it runs again over it.
    try std.testing.expectEqual(@as(usize, @intFromBool(!writing)), found.plan.superseded.len);
    try std.testing.expectEqual(@as(usize, 0), found.plan.unknown.len);
    try std.testing.expect(!found.refused());
    try std.testing.expectEqual(gate.Outcome.updated, try site.open("0.8.0"));
    try std.testing.expectEqual(gate.Outcome.unchanged, try site.open("0.8.0"));

    const names = try db.migration.applied(&site.connection, arena);

    var named: u32 = 0;
    var unreleased: u32 = 0;

    for (names) |row| {
        unreleased += @intFromBool(std.mem.eql(u8, row.name, db.migration.unreleased));
        named += @intFromBool(std.mem.eql(u8, row.name, released.name));
    }

    try std.testing.expectEqual(@as(u32, 1), named);
    try std.testing.expectEqual(@as(u32, @intFromBool(writing)), unreleased);
}
