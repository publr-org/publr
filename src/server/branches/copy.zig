const std = @import("std");
const Databases = @import("../../publr/extend/database.zig").Databases;
const testing = @import("../../publr/testing.zig");
const place = @import("place.zig");
const project_items = @import("../project_items.zig");

/// A project's own files: its apps, its plugins' sources and which of them are compiled in,
/// its tests.
const structure_folders = [_][]const u8{
    project_items.apps,
    project_items.plugins,
    project_items.tests,
};
/// What a copy takes from beside its source's database: the database itself is copied, and
/// the key its secrets are sealed with; nothing heavy is duplicated but the database (Dawid,
/// 2026-11-27). The plugins' modules and the media files are linked, not copied: each name in
/// the copy is another name for the source's very file, so no byte is written twice, and a
/// file the source removes later, or a source deleted whole, leaves the copy's name and its
/// bytes in place. Media the copy adds is its own. Nothing else in `data/` comes: agents'
/// logs, the backups made before updates, built pages, the copies kept there
/// (`environments`, `branches`).
const linked_folders = [_][]const u8{ "plugins", "media" };
/// What a media folder holds that is not its files: uploads arriving and resized copies,
/// made again where they are needed. Its trash is linked, so a removal can be undone in the
/// copy too.
const media_areas_left = [_][]const u8{ ".incoming", ".cache" };
const key_file = @import("left_behind.zig").key_file;
const structure_file = project_items.manifest;
const entries_max: u32 = 100_000;
/// Room kept free beyond what a copy writes: its server's journal, its log, its first pages.
pub const room_margin_bytes: u64 = 8 << 20;

/// Where a copy is made from: an environment's folder and its database.
pub const Source = struct {
    root: []const u8,
    db_path: []const u8,
};

/// A new environment or branch at `target`: the source's apps, plugin sources and
/// `publr.zon`, its database (all of it: content, people, secrets, settings) and its key,
/// with its plugins' modules and media files linked (`linked_folders`). With `base`, its
/// structure and database are kept as they are now under `base/` too, the same shape, for a
/// merge to compare against. The folder is removed again when any step fails.
pub fn project(
    io: std.Io,
    arena: std.mem.Allocator,
    databases: Databases,
    source: Source,
    target: []const u8,
    base: bool,
) !void {
    std.debug.assert(target.len > 0);
    std.debug.assert(source.db_path.len > 0);

    const cwd = std.Io.Dir.cwd();

    if (place.exists(io, target)) {
        return error.PathAlreadyExists;
    }

    if (!place.exists(io, source.db_path)) {
        return error.NoProject;
    }

    try cwd.createDirPath(io, try std.fs.path.join(arena, &.{ target, "data" }));
    errdefer cwd.deleteTree(io, target) catch |err| {
        std.log.warn("{s} left behind: {t}", .{ target, err });
    };

    try copy_structure(io, arena, source.root, target);
    try copy_database(io, arena, databases, source.db_path, target, base);
    try copy_key(io, arena, source.db_path, target);
    try link_beside(io, arena, source.db_path, target);

    if (base) {
        try copy_structure(io, arena, source.root, try path_in(arena, target, place.base_dir));
    }

    std.debug.assert(place.exists(io, try path_in(arena, target, place.db_path)));
}

/// How many bytes making a copy of `source` writes, as an environment and as a branch.
pub const Needed = struct {
    environment: u64,
    branch: u64,
};

/// What making a copy of `source` writes: its database (with what its journal holds), its
/// structure and its key, and `room_margin_bytes`; a branch the database and the structure
/// twice, for its `base/`. Links take no room worth counting.
pub fn bytes_needed(io: std.Io, arena: std.mem.Allocator, source: Source) !Needed {
    std.debug.assert(source.db_path.len > 0);
    std.debug.assert(source.root.len > 0);

    const journal = try std.fmt.allocPrint(arena, "{s}-wal", .{source.db_path});
    const database = size_of(io, source.db_path) + size_of(io, journal);
    var structure: u64 = size_of(io, try path_in(arena, source.root, structure_file));

    for (structure_folders) |name| {
        structure += try folder_bytes(io, arena, source.root, name);
    }

    const data_dir = std.fs.path.dirname(source.db_path) orelse ".";
    const key = size_of(io, try path_in(arena, data_dir, key_file));
    const once = database + structure;

    return .{
        .environment = once + key + room_margin_bytes,
        .branch = 2 * once + key + room_margin_bytes,
    };
}

fn size_of(io: std.Io, path: []const u8) u64 {
    std.debug.assert(path.len > 0);

    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return 0;

    return stat.size;
}

/// The bytes of every file `copy_folder` copies of `item` in `root`; 0 when it is not there.
fn folder_bytes(
    io: std.Io,
    arena: std.mem.Allocator,
    root: []const u8,
    item: []const u8,
) !u64 {
    std.debug.assert(root.len > 0);

    const from = try path_in(arena, root, item);

    var source = std.Io.Dir.cwd().openDir(io, from, .{
        .iterate = true,
    }) catch |err| {
        return if (err == error.FileNotFound) 0 else err;
    };
    defer source.close(io);
    var walker = try source.walk(arena);
    defer walker.deinit();
    var visited: u32 = 0;
    var total: u64 = 0;

    while (try walker.next(io)) |entry| {
        visited += 1;

        if (visited > entries_max) {
            return error.TooManyFiles;
        }

        if (project_items.left_behind(item, entry.basename)) {
            if (entry.kind == .directory) {
                walker.leave(io);
            }

            continue;
        }

        if (entry.kind == .file) {
            const stat = try source.statFile(io, entry.path, .{});

            total += stat.size;
        }
    }

    return total;
}

fn path_in(arena: std.mem.Allocator, root: []const u8, relative: []const u8) ![]const u8 {
    std.debug.assert(relative.len > 0);
    std.debug.assert(!std.fs.path.isAbsolute(relative));

    return std.fs.path.join(arena, &.{ root, relative });
}

fn copy_structure(io: std.Io, arena: std.mem.Allocator, from: []const u8, to: []const u8) !void {
    std.debug.assert(from.len > 0);
    std.debug.assert(to.len > 0);

    const cwd = std.Io.Dir.cwd();

    for (structure_folders) |name| {
        try copy_folder(io, arena, from, to, name);
    }

    const zon = try path_in(arena, from, structure_file);

    if (place.exists(io, zon)) {
        try cwd.createDirPath(io, to);
        try cwd.copyFile(zon, cwd, try path_in(arena, to, structure_file), io, .{});
    }
}

/// Every file of `item` in `from`, but what stays behind (`project_items.left_behind`).
/// Nothing when it is not there.
fn copy_folder(
    io: std.Io,
    arena: std.mem.Allocator,
    from: []const u8,
    to: []const u8,
    item: []const u8,
) !void {
    std.debug.assert(from.len > 0);
    std.debug.assert(!std.mem.eql(u8, from, to));

    var source = std.Io.Dir.cwd().openDir(io, try path_in(arena, from, item), .{
        .iterate = true,
    }) catch |err| {
        return if (err == error.FileNotFound) {} else err;
    };
    defer source.close(io);
    var target = try std.Io.Dir.cwd().createDirPathOpen(io, try path_in(arena, to, item), .{});
    defer target.close(io);
    var walker = try source.walk(arena);
    defer walker.deinit();
    var visited: u32 = 0;

    while (try walker.next(io)) |entry| {
        visited += 1;

        if (visited > entries_max) {
            return error.TooManyFiles;
        }

        if (project_items.left_behind(item, entry.basename)) {
            if (entry.kind == .directory) {
                walker.leave(io);
            }

            continue;
        }

        if (entry.kind == .file) {
            try source.copyFile(entry.path, target, entry.path, io, .{
                .make_path = true,
            });
        }
    }
}

/// The database copied whole, in one read, while its server may be writing; with `base`,
/// a second time under `base/`.
fn copy_database(
    io: std.Io,
    arena: std.mem.Allocator,
    databases: Databases,
    db_path: []const u8,
    target: []const u8,
    base: bool,
) !void {
    std.debug.assert(db_path.len > 0);
    std.debug.assert(target.len > 0);

    const connection = try databases.open(arena, try arena.dupeSentinel(u8, db_path, 0));
    defer connection.close(arena);

    try connection.copy_to(try path_in(arena, target, place.db_path));

    if (base) {
        const based = try std.fs.path.join(arena, &.{ target, place.base_dir, place.db_path });

        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(based).?);
        try connection.copy_to(based);
    }
}

/// The key beside the database, where the copy's database keeps it; none is fine.
fn copy_key(io: std.Io, arena: std.mem.Allocator, db_path: []const u8, target: []const u8) !void {
    std.debug.assert(db_path.len > 0);
    std.debug.assert(target.len > 0);

    const cwd = std.Io.Dir.cwd();
    const data_dir = std.fs.path.dirname(db_path) orelse ".";
    const key = try path_in(arena, data_dir, key_file);
    const to = try path_in(arena, target, "data/" ++ key_file);

    cwd.copyFile(key, cwd, to, io, .{}) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// The plugins' modules (which the database's rows name by hash) and the media files,
/// each linked where the copy's database keeps them (`linked_folders`).
fn link_beside(
    io: std.Io,
    arena: std.mem.Allocator,
    db_path: []const u8,
    target: []const u8,
) !void {
    std.debug.assert(db_path.len > 0);
    std.debug.assert(target.len > 0);

    const data_dir = std.fs.path.dirname(db_path) orelse ".";
    const to = try path_in(arena, target, "data");

    for (linked_folders) |name| {
        const from = try path_in(arena, data_dir, name);

        _ = try link_folder(io, arena, from, try path_in(arena, to, name), name);
    }
}

/// Links every file of `from` that belongs to `folder` at the same path under `to`, where no
/// file is yet; answers how many. The modules are the `.wasm` files at its top, never an
/// upload arriving; media is every file but its uploads arriving and its resized copies
/// (`media_areas_left`), and a file half written. Nothing when `from` is not there.
pub fn link_folder(
    io: std.Io,
    arena: std.mem.Allocator,
    from: []const u8,
    to: []const u8,
    folder: []const u8,
) !u32 {
    std.debug.assert(from.len > 0);
    std.debug.assert(!std.mem.eql(u8, from, to));

    const modules = std.mem.eql(u8, folder, "plugins");
    var source = std.Io.Dir.cwd().openDir(io, from, .{
        .iterate = true,
    }) catch |err| {
        return if (err == error.FileNotFound) 0 else err;
    };
    defer source.close(io);
    var target = try std.Io.Dir.cwd().createDirPathOpen(io, to, .{});
    defer target.close(io);
    var walker = try source.walk(arena);
    defer walker.deinit();
    var visited: u32 = 0;
    var linked: u32 = 0;

    while (try walker.next(io)) |entry| {
        visited += 1;

        if (visited > entries_max) {
            return error.TooManyFiles;
        }

        if (entry.kind == .directory) {
            if (modules or left_out(entry.path)) {
                walker.leave(io);
            }

            continue;
        }

        const wanted = if (modules)
            std.mem.endsWith(u8, entry.basename, ".wasm")
        else
            !std.mem.endsWith(u8, entry.basename, ".writing");

        if (entry.kind != .file or !wanted) {
            continue;
        }

        if (std.fs.path.dirname(entry.path)) |parent| {
            try target.createDirPath(io, parent);
        }

        source.hardLink(entry.path, target, entry.path, io, .{}) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        linked += 1;
    }

    return linked;
}

fn left_out(path: []const u8) bool {
    std.debug.assert(path.len > 0);

    for (media_areas_left) |area| {
        if (std.mem.eql(u8, path, area)) {
            return true;
        }
    }

    return false;
}

test "a copy carries the structure, the database and the key, and links modules and media" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    const io = std.testing.io;
    const root = try scratch.dir.realPathFileAlloc(io, ".", arena);
    const files = [_][2][]const u8{
        .{ "apps/www/app.zon", ".{}" },
        .{ "plugins/lms/main.zig", "pub const Plugin = struct {};" },
        .{ "plugins/lms/.zig-cache/o/junk", "junk" },
        .{ "plugins/lms/zig-out/lms.wasm", "junk" },
        .{ "publr.zon", ".{}" },
        .{ "tests/buy.spec.ts", "test" },
        .{ "tests/node_modules/playwright/index.js", "installed" },
        .{ "data/plugins/abc.wasm", "module" },
        .{ "data/plugins/incoming/upload.part", "part" },
        .{ "data/builds/lms.wasm", "built" },
        .{ "data/media/2026/11/cake-ab12.webp", "picture" },
        .{ "data/media/.trash/2026/10/old-cd34.webp", "trashed" },
        .{ "data/media/.cache/2026/11/cake-ab12_w400.webp", "resized" },
        .{ "data/media/.incoming/2026/11/new-ef56.webp", "arriving" },
        .{ "data/media/2026/11/half-0a0b.webp.writing", "half" },
        .{ "data/agents/c1.log", "log" },
        .{ "data/backups/2026-11-26T121658-0.8.2-to-0.8.2/backup.json", "{}" },
        .{ "data/secret.key", "key" },
        .{ "data/environments/staging/data/publr.db", "another copy" },
    };

    for (files) |file| {
        if (std.fs.path.dirname(file[0])) |parent| {
            try scratch.dir.createDirPath(io, parent);
        }

        try scratch.dir.writeFile(io, .{
            .sub_path = file[0],
            .data = file[1],
        });
    }

    const db_path = try path_in(arena, root, "data/publr.db");
    var site: testing.Site = undefined;
    try site.init();
    defer site.deinit();

    const made = try site.new_database(arena, try arena.dupeSentinel(u8, db_path, 0));

    made.close(arena);

    const source: Source = .{
        .root = root,
        .db_path = db_path,
    };
    const needed = try bytes_needed(io, arena, source);
    const database = size_of(io, db_path);

    try std.testing.expect(database > 0);
    try std.testing.expect(needed.environment >= database + room_margin_bytes);
    try std.testing.expect(needed.branch >= 2 * database + room_margin_bytes);
    try std.testing.expect(needed.branch < 2 * database + room_margin_bytes + 1024);

    const target = try path_in(arena, root, "data/branches/lms");
    try project(io, arena, site.databases(), source, target, true);
    try std.testing.expectError(
        error.PathAlreadyExists,
        project(io, arena, site.databases(), source, target, true),
    );

    const present = [_][]const u8{
        "apps/www/app.zon",                  "plugins/lms/main.zig",      "publr.zon",
        "data/publr.db",                     "data/plugins/abc.wasm",     "base/apps/www/app.zon",
        "base/publr.zon",                    "base/plugins/lms/main.zig", "base/data/publr.db",
        "data/media/2026/11/cake-ab12.webp", "data/secret.key",           "tests/buy.spec.ts",
        "base/tests/buy.spec.ts",
    };
    const absent = [_][]const u8{
        "plugins/lms/.zig-cache", "plugins/lms/zig-out",                       "data/builds",
        "data/plugins/incoming",  "data/branches",                             "data/environments",
        "data/backups",           "data/agents",                               "data/media/.cache",
        "data/media/.incoming",   "data/media/2026/11/half-0a0b.webp.writing", "tests/node_modules",
    };

    for (present) |relative| {
        try std.testing.expect(place.exists(io, try path_in(arena, target, relative)));
    }

    for (absent) |relative| {
        try std.testing.expect(!place.exists(io, try path_in(arena, target, relative)));
    }

    // Linked, not copied: the copy's names are the source's files, and outlive them.
    const shared = [_][]const u8{
        "data/media/2026/11/cake-ab12.webp",
        "data/media/.trash/2026/10/old-cd34.webp",
        "data/plugins/abc.wasm",
    };
    const copy_dir = try std.Io.Dir.cwd().openDir(io, target, .{});
    defer copy_dir.close(io);

    for (shared) |relative| {
        const theirs = try scratch.dir.statFile(io, relative, .{});
        const ours = try copy_dir.statFile(io, relative, .{});

        try std.testing.expectEqual(theirs.inode, ours.inode);
        try scratch.dir.deleteFile(io, relative);
    }

    var buffer: [16]u8 = undefined;

    try std.testing.expectEqualStrings(
        "picture",
        try copy_dir.readFile(io, "data/media/2026/11/cake-ab12.webp", &buffer),
    );

    const nowhere = try path_in(arena, root, "data/branches/none");
    const missing: Source = .{
        .root = root,
        .db_path = try path_in(arena, root, "none.db"),
    };
    const refused = project(io, arena, site.databases(), missing, nowhere, false);
    try std.testing.expectError(error.NoProject, refused);
    try std.testing.expect(!place.exists(io, nowhere));
}
