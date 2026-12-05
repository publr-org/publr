//! What a clone leaves behind (`clone-and-push.md`): a folder is the site without its
//! people, its secrets and the key that opens them, its plugins' internal records and this
//! site's sign-on settings. A branch sent up from one is still a copy of the site, verbatim
//! (Dawid, 2026-11-27), so it takes them from production: the people with everything that is
//! theirs (`people.replace`), and here the rest. Production's secrets replace whatever the
//! folder sent (a folder holds no key, so none of its own opens); internal records the folder
//! made stay beside production's. The site's logs (activity, errors, plugin log) are the
//! branch's own: they hold the folder's work its review shows, numbered from where the clone
//! left them, so production's would collide with them.
//!
//! SQL on core's tables, as in `people.zig`: an allowed exception for this built-in plugin.
const std = @import("std");
const Databases = @import("../../publr/extend/database.zig").Databases;
const testing = @import("../../publr/testing.zig");
const people = @import("people.zig");

pub const key_file = "secret.key";

const taken = [_][:0]const u8{
    "DELETE FROM main.secrets",
    "INSERT INTO main.secrets SELECT * FROM production.secrets",
    "INSERT OR IGNORE INTO main.internal_records SELECT * FROM production.internal_records",
    "INSERT OR IGNORE INTO main.internal_record_values " ++
        "SELECT * FROM production.internal_record_values " ++
        "WHERE record IN (SELECT id FROM main.internal_records)",
    "INSERT OR IGNORE INTO main.job_due_internal SELECT * FROM production.job_due_internal " ++
        "WHERE record IN (SELECT id FROM main.internal_records)",
    "DELETE FROM main.settings WHERE key LIKE 'sign\\_on.%' ESCAPE '\\'",
    "INSERT INTO main.settings SELECT * FROM production.settings " ++
        "WHERE key LIKE 'sign\\_on.%' ESCAPE '\\'",
    "INSERT OR IGNORE INTO main.sign_on_tokens SELECT * FROM production.sign_on_tokens",
};

/// The branch whose database is `copy_db` given what its clone left behind, from
/// production's database at `production_db` and the key beside it.
pub fn take(
    io: std.Io,
    databases: Databases,
    arena: std.mem.Allocator,
    copy_db: []const u8,
    production_db: []const u8,
) !void {
    std.debug.assert(copy_db.len > 0);
    std.debug.assert(production_db.len > 0);

    {
        const connection = try people.open(databases, arena, copy_db, production_db);
        defer connection.close(arena);

        try connection.run("BEGIN IMMEDIATE");
        errdefer connection.run("ROLLBACK") catch |err| {
            std.log.warn("left behind: rollback: {t}", .{err});
        };

        inline for (taken) |statement| {
            try connection.run(statement);
        }

        try connection.run("COMMIT");
    }

    const cwd = std.Io.Dir.cwd();
    const key = try std.fs.path.join(arena, &.{
        std.fs.path.dirname(production_db) orelse ".",
        key_file,
    });
    const copy_key = try std.fs.path.join(arena, &.{
        std.fs.path.dirname(copy_db) orelse ".",
        key_file,
    });

    // Without a file the key is `PUBLR_SECRET_KEY`, which each copy's server inherits.
    cwd.copyFile(key, cwd, copy_key, io, .{}) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

test "a pushed branch takes production's secrets, key, internal records and sign-on" {
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const io = std.testing.io;
    const root = try scratch.dir.realPathFileAlloc(io, ".", arena);

    try scratch.dir.createDirPath(io, "production");
    try scratch.dir.createDirPath(io, "branch/data");
    try scratch.dir.writeFile(io, .{
        .sub_path = "production/secret.key",
        .data = "production's key",
    });

    const production_path = try std.fs.path.join(arena, &.{ root, "production/publr.db" });
    const branch_path = try std.fs.path.join(arena, &.{ root, "branch/data/publr.db" });
    var site: testing.Site = undefined;
    try site.init();
    defer site.deinit();

    try people.made(&site, arena, production_path, "INSERT INTO secrets (name, sealed, " ++
        "updated_at) VALUES ('ai.key', x'01', 1); " ++
        "INSERT INTO internal_records (id, plugin, app, kind, document, version, " ++
        "created_at, updated_at) VALUES ('i1', 'orders', '', 'order', '{}', 1, 1, 1); " ++
        "INSERT INTO internal_record_values (record, field, value) VALUES ('i1', 'n', '7'); " ++
        "INSERT INTO job_due_internal (plugin, name, record, moment) " ++
        "VALUES ('orders', 'remind', 'i1', 9); " ++
        "INSERT INTO settings (key, value, updated_at) VALUES ('sign_on.secret', 'p', 1); " ++
        "INSERT INTO sign_on_tokens (id, expires_at) VALUES ('t1', 9)");
    try people.made(&site, arena, branch_path, "INSERT INTO secrets (name, sealed, " ++
        "updated_at) VALUES ('local', x'02', 1); " ++
        "INSERT INTO internal_records (id, plugin, app, kind, document, version, " ++
        "created_at, updated_at) VALUES ('i2', 'orders', '', 'order', '{}', 1, 1, 1); " ++
        "INSERT INTO settings (key, value, updated_at) VALUES ('sign_on.secret', 'local', 1)");

    try take(io, site.databases(), arena, branch_path, production_path);

    const branch = try people.opened(&site, arena, branch_path);
    defer branch.close(arena);

    const expected = [_]struct {
        i64,
        []const u8,
    }{
        .{ 1, "SELECT count(*) FROM secrets WHERE name = 'ai.key'" },
        .{ 1, "SELECT count(*) FROM secrets" },
        .{ 2, "SELECT count(*) FROM internal_records" },
        .{ 1, "SELECT count(*) FROM internal_record_values" },
        .{ 1, "SELECT count(*) FROM job_due_internal" },
        .{ 1, "SELECT count(*) FROM settings WHERE key = 'sign_on.secret' AND value = 'p'" },
        .{ 1, "SELECT count(*) FROM sign_on_tokens" },
    };

    inline for (expected) |check| {
        try std.testing.expectEqual(check[0], try people.count(branch, check[1]));
    }

    var buffer: [64]u8 = undefined;

    try std.testing.expectEqualStrings(
        "production's key",
        try scratch.dir.readFile(io, "branch/data/secret.key", &buffer),
    );
}
