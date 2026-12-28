const std = @import("std");
const db = @import("../../lib/db.zig");
const backup = @import("../gate/backup.zig");
const bundle = @import("../bundle.zig");

const Scratch = struct {
    folder: std.testing.TmpDir,
    root: []const u8,

    fn init(arena: std.mem.Allocator) !Scratch {
        std.debug.assert(bundle.format_version > 0);

        var folder = std.testing.tmpDir(.{});
        errdefer folder.cleanup();

        const root = try folder.dir.realPathFileAlloc(std.testing.io, ".", arena);

        std.debug.assert(std.fs.path.isAbsolute(root));

        return .{
            .folder = folder,
            .root = root,
        };
    }

    fn write(scratch: *Scratch, path: []const u8, data: []const u8) !void {
        std.debug.assert(path.len > 0);
        std.debug.assert(!std.fs.path.isAbsolute(path));

        if (std.fs.path.dirname(path)) |parent| {
            try scratch.folder.dir.createDirPath(std.testing.io, parent);
        }

        try scratch.folder.dir.writeFile(std.testing.io, .{
            .sub_path = path,
            .data = data,
        });
    }

    fn has(scratch: *Scratch, path: []const u8) bool {
        std.debug.assert(path.len > 0);
        std.debug.assert(!std.fs.path.isAbsolute(path));

        scratch.folder.dir.access(std.testing.io, path, .{}) catch return false;

        return true;
    }

    fn site(scratch: *const Scratch, arena: std.mem.Allocator) !backup.Site {
        std.debug.assert(scratch.root.len > 0);
        std.debug.assert(std.fs.path.isAbsolute(scratch.root));

        return .{
            .io = std.testing.io,
            .database = "publr.db",
            .data_dir = try std.fs.path.join(arena, &.{ scratch.root, "data" }),
            .project_dir = scratch.root,
        };
    }
};

const tables =
    \\CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_at INTEGER);
    \\CREATE TABLE sessions (id TEXT PRIMARY KEY);
    \\CREATE TABLE devices (id TEXT PRIMARY KEY);
    \\CREATE TABLE records (id TEXT PRIMARY KEY);
    \\INSERT INTO settings VALUES ('publr.release', '0.4.0', 0);
    \\INSERT INTO settings VALUES ('sign_on.issuer', 'http://localhost:8789', 0);
    \\INSERT INTO settings VALUES ('sign_onXissuer', 'kept', 0);
    \\INSERT INTO sessions VALUES ('s1');
    \\INSERT INTO devices VALUES ('d1');
    \\INSERT INTO records VALUES ('r1');
;

fn make_site(scratch: *Scratch, runtime: *db.Runtime, arena: std.mem.Allocator) !void {
    std.debug.assert(scratch.root.len > 0);
    std.debug.assert(tables.len > 0);

    const files = [_][2][]const u8{
        .{ "data/media/a/photo.webp", "pixels" },
        .{ "data/media/.cache/a/thumb.webp", "cached" },
        .{ "data/plugins/abc.wasm", "code" },
        .{ "data/plugins/incoming/half.wasm", "half" },
        .{ "data/backups/old/publr.db", "old" },
        .{ "data/agents/one.log", "log" },
        .{ "data/secret.key", "00ff" },
        .{ "data/publr.db.serve", "8080 key" },
        .{ "apps/www/app.zon", ".{}" },
        .{ "plugins/shop/main.zig", "pub const shop = 1;" },
        .{ "plugins/shop/zig-out/shop.wasm", "built" },
        .{ "publr.zon", ".{ .name = \"ada\" }" },
        .{ "site.json", "{}" },
        .{ "output/index.html", "<p>built</p>" },
    };

    for (files) |file| {
        try scratch.write(file[0], file[1]);
    }

    const path = try std.fs.path.joinZ(arena, &.{ scratch.root, "data", "publr.db" });
    var connection = try db.open(runtime, path);
    defer connection.close();

    try connection.exec(tables);
}

fn count(runtime: *db.Runtime, path: [:0]const u8, comptime sql: []const u8) !i64 {
    std.debug.assert(path.len > 0);
    std.debug.assert(sql.len > 0);

    var connection = try db.open(runtime, path);
    defer connection.close();
    var statement = try connection.prepare(sql);
    defer statement.finalize();

    _ = try statement.step();

    return statement.read_int();
}

test "a packed site unpacks elsewhere as it was, without this machine's things" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var runtime = try db.Runtime.init(.{});
    defer runtime.deinit();
    var source = try Scratch.init(arena);
    defer source.folder.cleanup();
    var target = try Scratch.init(arena);
    defer target.folder.cleanup();

    try make_site(&source, &runtime, arena);

    const file = try std.fs.path.join(arena, &.{ source.root, "ada.exported" });
    const made = try bundle.export_to(try source.site(arena), arena, file, "ada", .{});

    try std.testing.expectEqualStrings("0.4.0", made.manifest.release);
    try std.testing.expectEqual(@as(u32, 7), made.files);

    const manifest = try bundle.import_from(try target.site(arena), arena, file, .{});

    try std.testing.expectEqualStrings("ada", manifest.name);

    for ([_][]const u8{
        "data/publr.db",   "data/media/a/photo.webp", "data/plugins/abc.wasm",
        "data/secret.key", "apps/www/app.zon",        "plugins/shop/main.zig",
        "publr.zon",
    }) |kept| {
        try std.testing.expect(target.has(kept));
    }

    for ([_][]const u8{
        "data/media/.cache", "data/plugins/incoming", "data/backups",
        "data/agents",       "data/publr.db.serve",   "plugins/shop/zig-out",
        "site.json",         "output",
    }) |left| {
        try std.testing.expect(!target.has(left));
    }

    const database = try std.fs.path.joinZ(arena, &.{ target.root, "data", "publr.db" });

    const sessions = try count(&runtime, database, "SELECT count(*) FROM sessions");
    const devices = try count(&runtime, database, "SELECT count(*) FROM devices");
    const records = try count(&runtime, database, "SELECT count(*) FROM records");
    const settings = try count(&runtime, database, "SELECT count(*) FROM settings");

    try std.testing.expectEqual(@as(i64, 0), sessions);
    try std.testing.expectEqual(@as(i64, 0), devices);
    try std.testing.expectEqual(@as(i64, 1), records);
    try std.testing.expectEqual(@as(i64, 2), settings);

    // Never over a site: the database is there now.
    const again = bundle.import_from(try target.site(arena), arena, file, .{});

    try std.testing.expectError(error.SiteExists, again);
}

test "a clone goes without other people, secrets, logs and the site's copies" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var runtime = try db.Runtime.init(.{});
    defer runtime.deinit();
    var scratch = try Scratch.init(arena);
    defer scratch.folder.cleanup();
    var landing = try Scratch.init(arena);
    defer landing.folder.cleanup();

    try make_site(&scratch, &runtime, arena);
    try scratch.write("data/branches/b/data/publr.db", "copy");

    const database = try std.fs.path.joinZ(arena, &.{ scratch.root, "data", "publr.db" });
    var connection = try db.open(&runtime, database);

    try connection.exec(
        \\CREATE TABLE users (id TEXT PRIMARY KEY);
        \\CREATE TABLE user_roles (user_id TEXT REFERENCES users(id) ON DELETE CASCADE, role TEXT,
        \\  PRIMARY KEY (user_id, role));
        \\CREATE TABLE activity (id INTEGER PRIMARY KEY);
        \\CREATE TABLE activity_units (unit TEXT, activity INTEGER REFERENCES activity(id));
        \\CREATE TABLE errors (id INTEGER PRIMARY KEY);
        \\CREATE TABLE plugin_log (id INTEGER PRIMARY KEY);
        \\CREATE TABLE secrets (name TEXT PRIMARY KEY);
        \\CREATE TABLE connections (plugin TEXT, name TEXT, PRIMARY KEY (plugin, name));
        \\CREATE TABLE internal_records (id TEXT PRIMARY KEY);
        \\INSERT INTO users VALUES ('ada'), ('bob');
        \\INSERT INTO activity VALUES (1);
        \\INSERT INTO activity_units VALUES ('plugin:shop', 1);
        \\INSERT INTO secrets VALUES ('key');
        \\INSERT INTO connections VALUES ('booking', 'google');
        \\INSERT INTO internal_records VALUES ('order');
    );
    connection.close();

    const out = try std.fs.path.join(arena, &.{ scratch.root, "clone.site.tar.gz" });

    _ = try bundle.pack_clone(try scratch.site(arena), arena, out, "ada", .{
        .keep_user = "ada",
    });
    _ = try bundle.unpack(try landing.site(arena), arena, out, .{});

    const there = try std.fs.path.joinZ(arena, &.{ landing.root, "data", "publr.db" });
    const users = try count(&runtime, there, "SELECT count(*) FROM users");
    const roles = try count(&runtime, there, "SELECT count(*) FROM user_roles");
    const logged = try count(&runtime, there, "SELECT count(*) FROM activity");
    const secrets = try count(&runtime, there, "SELECT count(*) FROM secrets");
    const connected = try count(&runtime, there, "SELECT count(*) FROM connections");
    const cwd = std.Io.Dir.cwd();
    const key = try std.fs.path.join(arena, &.{ landing.root, "data", "secret.key" });
    const copies = try std.fs.path.join(arena, &.{ landing.root, "data", "branches" });

    try std.testing.expectEqual(@as(i64, 1), users);
    try std.testing.expectEqual(@as(i64, 1), roles);
    try std.testing.expectEqual(@as(i64, 0), logged);
    try std.testing.expectEqual(@as(i64, 0), secrets);
    try std.testing.expectEqual(@as(i64, 0), connected);
    try std.testing.expectError(error.FileNotFound, cwd.access(std.testing.io, key, .{}));
    try std.testing.expectError(error.FileNotFound, cwd.access(std.testing.io, copies, .{}));
}

test "a project on Cloud, its data and its files in one folder, goes with its modules" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var runtime = try db.Runtime.init(.{});
    defer runtime.deinit();
    var cloud = try Scratch.init(arena);
    defer cloud.folder.cleanup();
    var pulled = try Scratch.init(arena);
    defer pulled.folder.cleanup();
    var moved = try Scratch.init(arena);
    defer moved.folder.cleanup();
    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const module = "plugins/" ++ hash ++ ".wasm";

    for ([_][2][]const u8{
        .{ module, "code" },
        .{ "plugins/shop/main.zig", "pub const shop = 1;" },
        .{ "plugins/incoming/half.wasm", "half" },
        .{ "apps/www/app.zon", ".{}" },
        .{ "publr.zon", ".{ .name = \"ada\" }" },
    }) |file| {
        try cloud.write(file[0], file[1]);
    }

    const database = try std.fs.path.joinZ(arena, &.{ cloud.root, "publr.db" });
    var connection = try db.open(&runtime, database);

    try connection.exec(tables);
    connection.close();

    // Never into the drive itself, which would pack it into itself.
    var outside = try Scratch.init(arena);
    defer outside.folder.cleanup();
    const to = try std.fs.path.join(arena, &.{ outside.root, "down.exported" });

    _ = try bundle.export_to(drive(&cloud), arena, to, "ada", .{});
    _ = try bundle.import_from(try pulled.site(arena), arena, to, .{});

    // The module beside the database, never among the sources.
    try std.testing.expect(pulled.has("data/" ++ module));
    try std.testing.expect(!pulled.has(module));
    try std.testing.expect(pulled.has("plugins/shop/main.zig"));

    for ([_][]const u8{ "data/plugins/shop", "data/plugins/incoming", "data/apps" }) |left| {
        try std.testing.expect(!pulled.has(left));
    }

    const back = try std.fs.path.join(arena, &.{ outside.root, "back.exported" });

    _ = try bundle.export_to(try pulled.site(arena), arena, back, "ada", .{});
    _ = try bundle.import_from(drive(&moved), arena, back, .{});

    try std.testing.expect(moved.has(module));
    try std.testing.expect(moved.has("plugins/shop/main.zig"));
}

test "a project's tests go to Cloud and come back, never among its data" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var runtime = try db.Runtime.init(.{});
    defer runtime.deinit();
    var source = try Scratch.init(arena);
    defer source.folder.cleanup();
    var cloud = try Scratch.init(arena);
    defer cloud.folder.cleanup();
    var pulled = try Scratch.init(arena);
    defer pulled.folder.cleanup();
    var outside = try Scratch.init(arena);
    defer outside.folder.cleanup();

    try make_site(&source, &runtime, arena);
    try source.write("tests/buy.spec.ts", "test");
    try source.write("tests/node_modules/playwright/index.js", "installed");

    const up = try std.fs.path.join(arena, &.{ outside.root, "up.exported" });
    const down = try std.fs.path.join(arena, &.{ outside.root, "down.exported" });

    _ = try bundle.export_to(try source.site(arena), arena, up, "ada", .{});
    _ = try bundle.import_from(drive(&cloud), arena, up, .{});
    try std.testing.expect(cloud.has("tests/buy.spec.ts"));
    try std.testing.expect(!cloud.has("tests/node_modules"));

    _ = try bundle.export_to(drive(&cloud), arena, down, "ada", .{});
    _ = try bundle.import_from(try pulled.site(arena), arena, down, .{});
    try std.testing.expect(pulled.has("tests/buy.spec.ts"));
    try std.testing.expect(!pulled.has("data/tests"));
}

test "an export with tests is told as newer, and one without them is as it was" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var runtime = try db.Runtime.init(.{});
    defer runtime.deinit();
    var source = try Scratch.init(arena);
    defer source.folder.cleanup();
    var target = try Scratch.init(arena);
    defer target.folder.cleanup();
    var outside = try Scratch.init(arena);
    defer outside.folder.cleanup();

    try make_site(&source, &runtime, arena);

    const site = try source.site(arena);
    const before = try std.fs.path.join(arena, &.{ outside.root, "before" });
    const along = try std.fs.path.join(arena, &.{ outside.root, "along" });
    const left = try std.fs.path.join(arena, &.{ outside.root, "left" });
    const none = try bundle.export_to(site, arena, before, "ada", .{});

    try std.testing.expectEqual(bundle.format_version_without_tests, none.manifest.version);
    try source.write("tests/buy.spec.ts", "test");

    const with = try bundle.export_to(site, arena, along, "ada", .{});
    const without = try bundle.export_to(site, arena, left, "ada", .{
        .tests = false,
    });

    try std.testing.expectEqual(bundle.format_version, with.manifest.version);
    try std.testing.expectEqual(bundle.format_version_without_tests, without.manifest.version);
    try std.testing.expect(outside.has("along/site/tests/buy.spec.ts"));
    try std.testing.expect(!outside.has("left/site/tests"));

    _ = try bundle.import_from(try target.site(arena), arena, left, .{});
    try std.testing.expect(!target.has("tests"));
}

/// A project on Cloud: one folder holds its database, its modules and its files.
fn drive(scratch: *const Scratch) backup.Site {
    std.debug.assert(scratch.root.len > 0);

    return .{
        .io = std.testing.io,
        .database = "publr.db",
        .data_dir = scratch.root,
        .project_dir = scratch.root,
    };
}

test "importing refuses what is not an export, and one past the limit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var runtime = try db.Runtime.init(.{});
    defer runtime.deinit();
    var source = try Scratch.init(arena);
    defer source.folder.cleanup();
    var target = try Scratch.init(arena);
    defer target.folder.cleanup();

    try source.write("plain/notes.txt", "not an export at all");

    const plain = try std.fs.path.join(arena, &.{ source.root, "plain" });
    const refused = bundle.import_from(try target.site(arena), arena, plain, .{});

    try std.testing.expectError(error.NotABundle, refused);
    try make_site(&source, &runtime, arena);

    const file = try std.fs.path.join(arena, &.{ source.root, "ada.exported" });

    _ = try bundle.export_to(try source.site(arena), arena, file, "ada", .{});

    const big = bundle.import_from(try target.site(arena), arena, file, .{
        .bytes_max = 8,
    });

    try std.testing.expectError(error.TooLarge, big);
    try std.testing.expect(!target.has("data/publr.db"));
}
