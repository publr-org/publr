const std = @import("std");
const db = @import("../../lib/db.zig");
const settings = @import("../../store/settings.zig");
const activity = @import("../../store/activity.zig");
const backup = @import("../gate/backup.zig");
const gate = @import("../gate.zig");
const bundle = @import("../bundle.zig");
const project_items = @import("../project_items.zig");
const clone_rules = @import("clone.zig");
const module_files = @import("../sandboxed_plugins/files.zig");

/// Folders under the data folder that are this machine's: backups, agents' logs and
/// screens, plugin builds, and installs that never finished.
const data_left_out = [_][]const u8{ "backups", "agents", "builds", "plugins/incoming" };
/// Rows that belong to this machine, deleted from the snapshot: who is signed in, the
/// devices and the sign-on it trusts, live agents and the build index (the built pages stay
/// behind, so the next host builds them all). The activity and error logs are append-only
/// and go with the site.
const local_rows = [_][:0]const u8{
    "DELETE FROM sessions",
    "DELETE FROM devices",
    "DELETE FROM device_requests",
    "DELETE FROM sign_on_tokens",
    "DELETE FROM settings WHERE key LIKE 'sign\\_on.%' ESCAPE '\\'",
    "DELETE FROM ai_activity",
    "DELETE FROM ai_browsers",
    "DELETE FROM deps_edges",
    "DELETE FROM deps_artifacts",
    "DELETE FROM deps_pending",
    "DELETE FROM deps_meta",
};
const plugins_dir = project_items.plugins;
pub const Clone = clone_rules.Clone;
/// Beside the bundle while it is made: the database copied into it.
pub const snapshot_suffix = ".snapshot";

/// How far a pack is, read from another thread. The database copy is followed by the
/// snapshot's size (SQLite says nothing while it copies); the archive by the bytes put in it,
/// of what a pass over the files first measured.
pub const Progress = struct {
    stage: std.atomic.Value(u8) = .init(@backingInt(Stage.copying)),
    done: std.atomic.Value(u64) = .init(0),
    total: std.atomic.Value(u64) = .init(0),

    pub const Stage = enum(u8) {
        copying,
        /// This machine's rows, and what a clone leaves, taken out of the copy.
        clearing,
        archiving,
        finished,
    };

    pub fn enter(progress: *Progress, stage: Stage) void {
        std.debug.assert(@backingInt(stage) > progress.stage.load(.acquire) or stage == .copying);

        progress.stage.store(@backingInt(stage), .release);
    }
};

/// Counts what passes through a reader into a pack's `done`; read as a hasher would be.
const Tally = struct {
    done: *std.atomic.Value(u64),

    pub fn update(tally: *Tally, bytes: []const u8) void {
        _ = tally.done.fetchAdd(bytes.len, .monotonic);
    }
};

const copy_buffer_bytes: u32 = 64 << 10;

const Compressor = struct {
    window: [std.compress.flate.max_window_len]u8,
    compress: std.compress.flate.Compress,
};

/// What an export takes along.
pub const Taken = struct {
    /// What a clone leaves stays behind.
    clone: ?Clone = null,
    /// False: without the project's tests, for a Publr that does not take them.
    tests: bool = true,
};

/// The site written into `folder` (missing or empty) as a bundle's files, unpacked: the
/// manifest, `data/` with the snapshot, `site/` with the project's items. What `pack` puts in
/// one archive, for tooling that moves the site in its own way (`site export`). With
/// `clone`, what a clone leaves stays behind as in `pack_clone`.
pub fn export_to(
    site: backup.Site,
    arena: std.mem.Allocator,
    folder: []const u8,
    name: []const u8,
    wanted: Taken,
) !bundle.Packed {
    std.debug.assert(folder.len > 0);
    std.debug.assert(name.len > 0);

    const io = site.io;
    const cwd = std.Io.Dir.cwd();

    try cwd.createDirPath(io, folder);

    if (!try empty(io, folder)) {
        return error.FolderNotEmpty;
    }

    // Inside the data folder it would be packed into itself.
    const at = try cwd.realPathFileAlloc(io, folder, arena);

    const inside = std.mem.startsWith(u8, at, site.data_dir) and
        (at.len == site.data_dir.len or at[site.data_dir.len] == std.fs.path.sep);

    if (inside) {
        try cwd.deleteDir(io, folder);
        return error.FolderInsideSite;
    }

    errdefer cwd.deleteTree(io, folder) catch |err| {
        std.log.warn("removing the unfinished {s}: {t}", .{ folder, err });
    };

    const data = try std.fs.path.join(arena, &.{ folder, "data" });

    try cwd.createDirPath(io, data);

    const snapshot = try std.fs.path.joinZ(arena, &.{ data, site.database });
    const taken = try take_snapshot(site, arena, snapshot, wanted.clone);
    const manifest = try manifest_of(site, taken, name, wanted.clone, wanted.tests);
    var archive: Archive = .{
        .site = site,
        .arena = arena,
        .clone = wanted.clone,
        .tests = wanted.tests,
        .folder = folder,
        .tar = .{
            .underlying_writer = undefined,
        },
    };

    try archive.add_all(manifest, snapshot);

    return .{
        .manifest = manifest,
        .files = archive.files,
        .bytes = archive.bytes,
        .parts = archive.parts,
    };
}

fn empty(io: std.Io, folder: []const u8) !bool {
    std.debug.assert(folder.len > 0);

    var dir = try std.Io.Dir.cwd().openDir(io, folder, .{
        .iterate = true,
    });
    defer dir.close(io);
    var iterator = dir.iterate();

    return (try iterator.next(io)) == null;
}

fn manifest_of(
    site: backup.Site,
    taken: Snapshot,
    name: []const u8,
    clone: ?Clone,
    tests: bool,
) !bundle.Manifest {
    std.debug.assert(name.len > 0);

    return .{
        .version = if (tests and try holds_tests(site))
            bundle.format_version
        else
            bundle.format_version_without_tests,
        .release = taken.release,
        .latest_change = taken.latest_change,
        .name = name,
        .made_at_ms = @import("../../sdk.zig").context.wall_clock_ms(site.io),
        .database = site.database,
        .placeholders = if (clone) |wanted| wanted.placeholders else &.{},
    };
}

fn holds_tests(site: backup.Site) !bool {
    std.debug.assert(std.fs.path.isAbsolute(site.project_dir));

    var dir = try std.Io.Dir.cwd().openDir(site.io, site.project_dir, .{});
    defer dir.close(site.io);

    dir.access(site.io, project_items.tests, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };

    return true;
}

/// As `pack`, without what stays behind on a clone.
pub fn pack_clone(
    site: backup.Site,
    arena: std.mem.Allocator,
    out_path: []const u8,
    name: []const u8,
    clone: Clone,
) !bundle.Packed {
    return pack_with(site, arena, out_path, name, clone);
}

fn pack_with(
    site: backup.Site,
    arena: std.mem.Allocator,
    out_path: []const u8,
    name: []const u8,
    clone: ?Clone,
) !bundle.Packed {
    std.debug.assert(out_path.len > 0);
    std.debug.assert(name.len > 0);

    const io = site.io;
    const cwd = std.Io.Dir.cwd();
    const snapshot = try std.fmt.allocPrintSentinel(arena, "{s}" ++ snapshot_suffix, .{
        out_path,
    }, 0);

    try remove_if_there(io, snapshot);
    defer remove_if_there(io, snapshot) catch |err| {
        std.log.warn("removing {s}: {t}", .{ snapshot, err });
    };

    const taken = try take_snapshot(site, arena, snapshot, clone);
    const manifest = try manifest_of(site, taken, name, clone, true);
    var file = try cwd.createFile(io, out_path, .{});
    defer file.close(io);
    errdefer remove_if_there(io, out_path) catch |err| {
        std.log.warn("removing the unfinished {s}: {t}", .{ out_path, err });
    };

    var file_buffer: [copy_buffer_bytes]u8 = undefined;
    var file_writer = file.writer(io, &file_buffer);
    const compressor = try std.heap.page_allocator.create(Compressor);
    defer std.heap.page_allocator.destroy(compressor);

    // A clone is mostly media that is compressed already: packing it hard only costs time.
    const level: std.compress.flate.Compress.Options = if (clone != null) .fastest else .default;

    compressor.compress = try .init(&file_writer.interface, &compressor.window, .gzip, level);

    const progress = if (clone) |wanted| wanted.progress else null;

    if (progress) |watched| {
        watched.total.store(try measured(site, arena, clone.?, manifest, snapshot), .release);
        watched.enter(.archiving);
    }

    var archive: Archive = .{
        .site = site,
        .arena = arena,
        .clone = clone,
        .progress = progress,
        .tar = .{
            .underlying_writer = &compressor.compress.writer,
        },
    };

    try archive.add_all(manifest, snapshot);
    try compressor.compress.finish();
    try file_writer.interface.flush();

    return .{
        .manifest = manifest,
        .files = archive.files,
        .bytes = archive.bytes,
        .parts = archive.parts,
    };
}

/// The bytes the archive will take in: the same pass over the files, counting only.
fn measured(
    site: backup.Site,
    arena: std.mem.Allocator,
    clone: Clone,
    manifest: bundle.Manifest,
    snapshot: []const u8,
) !u64 {
    std.debug.assert(snapshot.len > 0);

    var discarding: std.Io.Writer.Discarding = .init(&.{});
    var measuring: Archive = .{
        .site = site,
        .arena = arena,
        .clone = clone,
        .measuring = true,
        .tar = .{
            .underlying_writer = &discarding.writer,
        },
    };

    try measuring.add_all(manifest, snapshot);

    return measuring.bytes;
}

fn remove_if_there(io: std.Io, path: []const u8) !void {
    std.debug.assert(path.len > 0);
    std.debug.assert(!std.mem.endsWith(u8, path, "/"));

    std.Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// `sources` is the project's `plugins/`, which a project on Cloud shares with its installed
/// plugins' modules.
const Tree = enum { data, project, sources, tests };

const Archive = struct {
    site: backup.Site,
    arena: std.mem.Allocator,
    /// Leaves what a clone leaves.
    clone: ?Clone = null,
    /// False: the project's tests stay behind.
    tests: bool = true,
    /// Counts the bytes put in, for whoever follows the pack.
    progress: ?*Progress = null,
    /// Only counts the files and their bytes, writing nothing.
    measuring: bool = false,
    /// Files copied under this folder instead of into the archive (`export_to`).
    folder: ?[]const u8 = null,
    tar: std.tar.Writer,
    files: u32 = 0,
    bytes: u64 = 0,
    parts: bundle.Parts = .{},

    fn add_all(archive: *Archive, manifest: bundle.Manifest, snapshot: []const u8) !void {
        std.debug.assert(snapshot.len > 0);
        std.debug.assert(archive.files == 0);

        const site = archive.site;
        // JSON at the edge: the bundle's manifest file, written into the archive on disk.
        const about = try std.json.Stringify.valueAlloc(archive.arena, manifest, .{
            .whitespace = .indent_2,
        });

        if (archive.folder) |folder| {
            const io = site.io;
            const at = try std.fs.path.join(archive.arena, &.{ folder, bundle.manifest_name });
            const stat = try std.Io.Dir.cwd().statFile(io, snapshot, .{});

            // The snapshot was taken in its place.
            try std.Io.Dir.cwd().writeFile(io, .{
                .sub_path = at,
                .data = about,
            });
            archive.files += 1;
            archive.bytes += stat.size;
            archive.parts.count("data/publr.db", stat.size);
        } else {
            if (!archive.measuring) {
                try archive.tar.writeFileBytes(bundle.manifest_name, about, .{});
            }

            try archive.add_file(snapshot, try join(archive.arena, "data", site.database));
        }

        try archive.add_tree(site.data_dir, "data", .data);

        for (bundle.project_items) |item| {
            if (!archive.tests and std.mem.eql(u8, item, project_items.tests)) {
                continue;
            }

            try archive.add_project_item(item);
        }

        if (!archive.measuring and archive.folder == null) {
            try archive.tar.finishPedantically();
        }
    }

    fn add_file(archive: *Archive, path: []const u8, name: []const u8) !void {
        std.debug.assert(path.len > 0);
        std.debug.assert(name.len > 0);

        const io = archive.site.io;
        var file = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        var buffer: [copy_buffer_bytes]u8 = undefined;
        var reader = file.reader(io, &buffer);
        const size = try reader.getSize();

        if (archive.folder) |folder| {
            try copy_into(io, archive.arena, folder, name, &reader.interface);
        } else if (!archive.measuring) {
            try archive.stream(name, size, &reader.interface);
        }

        archive.files += 1;
        archive.bytes += size;
        archive.parts.count(name, size);
    }

    /// One file's bytes into `folder/<name>`; the secrets' key its owner's alone, as it was.
    fn copy_into(
        io: std.Io,
        arena: std.mem.Allocator,
        folder: []const u8,
        name: []const u8,
        reader: *std.Io.Reader,
    ) !void {
        std.debug.assert(name.len > 0);
        std.debug.assert(name[0] != '/');

        const cwd = std.Io.Dir.cwd();
        const target = try std.fs.path.join(arena, &.{ folder, name });
        const private = std.mem.eql(u8, std.fs.path.basename(target), "secret.key");

        try cwd.createDirPath(io, std.fs.path.dirname(target).?);

        var out = try cwd.createFile(io, target, .{
            .exclusive = true,
            .permissions = if (private) .fromMode(0o600) else .default_file,
        });
        defer out.close(io);
        var buffer: [copy_buffer_bytes]u8 = undefined;
        var writer = out.writer(io, &buffer);

        _ = try reader.streamRemaining(&writer.interface);
        try writer.interface.flush();
    }

    /// One file's bytes into the archive, counted for whoever follows the pack.
    fn stream(archive: *Archive, name: []const u8, size: u64, reader: *std.Io.Reader) !void {
        std.debug.assert(name.len > 0);
        std.debug.assert(!archive.measuring);

        const progress = archive.progress orelse {
            return archive.tar.writeFileStream(name, size, reader, .{});
        };
        var through: [copy_buffer_bytes]u8 = undefined;
        var counted = reader.hashed(Tally{
            .done = &progress.done,
        }, &through);

        try archive.tar.writeFileStream(name, size, &counted.reader, .{});
    }

    /// Every file under `root`, named `<prefix>/<its path>`, but what stays behind.
    fn add_tree(archive: *Archive, root: []const u8, prefix: []const u8, tree: Tree) !void {
        std.debug.assert(std.fs.path.isAbsolute(root));
        std.debug.assert(prefix.len > 0);

        const io = archive.site.io;
        var dir = try std.Io.Dir.cwd().openDir(io, root, .{
            .iterate = true,
        });
        defer dir.close(io);
        var walker = try dir.walk(archive.arena);
        defer walker.deinit();

        while (try walker.next(io)) |entry| {
            const cloned_out = if (archive.clone) |wanted|
                tree == .data and clone_rules.leaves(wanted, entry.path)
            else
                false;

            if (cloned_out or left_out(archive.site, entry.path, entry.basename, tree)) {
                if (entry.kind == .directory) {
                    walker.leave(io);
                }

                continue;
            }

            if (entry.kind != .file) {
                continue;
            }

            const relative = try slashed(archive.arena, entry.path);
            const path = try std.fs.path.join(archive.arena, &.{ root, entry.path });

            try archive.add_file(path, try join(archive.arena, prefix, relative));
        }
    }

    /// `site/<item>` when the project folder has it.
    fn add_project_item(archive: *Archive, item: []const u8) !void {
        std.debug.assert(item.len > 0);
        std.debug.assert(archive.files > 0);

        const site = archive.site;
        const path = try std.fs.path.join(archive.arena, &.{ site.project_dir, item });
        const stat = std.Io.Dir.cwd().statFile(site.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        const name = try join(archive.arena, "site", item);

        if (stat.kind == .directory) {
            const tree: Tree = if (std.mem.eql(u8, item, plugins_dir))
                .sources
            else if (std.mem.eql(u8, item, project_items.tests))
                .tests
            else
                .project;

            return archive.add_tree(path, name, tree);
        }

        try archive.add_file(path, name);
    }
};

/// What stays behind: dot files and folders (caches, unfinished uploads, `.DS_Store`),
/// build output, and in the data folder the database itself (the snapshot stands for it,
/// its journal and serve marker too) and this machine's folders. In a folder that is
/// both (a Cloud project), the project's items go under `site/` instead, but the installed
/// plugins' modules, kept among the plugins' sources there, stay `data/`'s.
pub fn left_out(site: backup.Site, path: []const u8, basename: []const u8, tree: Tree) bool {
    std.debug.assert(path.len > 0);
    std.debug.assert(basename.len > 0);

    if (basename[0] == '.' or std.mem.eql(u8, basename, "zig-out")) {
        return true;
    }

    if (tree == .project) {
        return false;
    }

    if (tree == .tests) {
        return project_items.left_behind(project_items.tests, basename);
    }

    if (tree == .sources) {
        return is_module(path);
    }

    const top_level = std.mem.indexOfScalar(u8, path, std.fs.path.sep) == null;

    if (top_level and std.mem.startsWith(u8, path, site.database)) {
        return true;
    }

    for (data_left_out) |kept| {
        if (same_path(path, kept)) {
            return true;
        }
    }

    if (!std.mem.eql(u8, site.project_dir, site.data_dir)) {
        return false;
    }

    for (bundle.project_items) |item| {
        if (std.mem.eql(u8, path, item)) {
            return !std.mem.eql(u8, item, plugins_dir);
        }
    }

    const parent = std.fs.path.dirname(path) orelse return false;

    return std.mem.eql(u8, parent, plugins_dir) and !is_module(basename);
}

/// Whether `path`, from a `plugins/` folder, is an installed plugin's module: `<hash>.wasm`.
fn is_module(path: []const u8) bool {
    std.debug.assert(plugins_dir.len > 0);

    const stem = std.mem.cutSuffix(u8, path, ".wasm") orelse return false;

    return module_files.valid_hash(stem);
}

const Snapshot = struct {
    /// The release that last opened it, empty for none.
    release: []const u8,
    latest_change: i64,
};

/// The database copied to `path`, consistent while a server writes to the original
/// (`VACUUM INTO`), with this machine's rows taken out and the pages that held them
/// rewritten.
fn take_snapshot(
    site: backup.Site,
    arena: std.mem.Allocator,
    path: [:0]const u8,
    clone: ?Clone,
) !Snapshot {
    std.debug.assert(path.len > 0);
    std.debug.assert(local_rows.len > 0);

    // Never in a server: its own SQLite would be shut down with this one (`clone-pack-run`).
    var runtime = try db.Runtime.init(.{});
    defer runtime.deinit();

    try copy_database(site, arena, &runtime, path);

    if (clone) |wanted| {
        if (wanted.progress) |progress| {
            progress.enter(.clearing);
        }
    }

    var copy = try db.open(&runtime, path);
    defer copy.close();

    // Read before a clone empties the log.
    const latest_change = if (try db.schema.has_table(&copy, "activity"))
        try activity.latest(&copy)
    else
        0;

    inline for (local_rows) |statement| {
        if (try db.schema.has_table(&copy, comptime table_of(statement))) {
            try copy.exec(statement);
        }
    }

    if (clone) |wanted| {
        try clone_rules.clear(&copy, wanted);
    }

    try copy.exec("PRAGMA journal_mode = DELETE");

    var vacuum = try copy.prepare("VACUUM");
    defer vacuum.finalize();
    // SQLite counts VACUUM as a read-only statement, which `exec` refuses.
    const row = try vacuum.step();

    std.debug.assert(!row);

    const release = if (try db.schema.has_table(&copy, "settings"))
        try settings.get(&copy, arena, gate.release_key) orelse ""
    else
        "";

    return .{
        .release = release,
        .latest_change = latest_change,
    };
}

fn copy_database(
    site: backup.Site,
    arena: std.mem.Allocator,
    runtime: *db.Runtime,
    path: [:0]const u8,
) !void {
    std.debug.assert(path.len > 0);
    std.debug.assert(site.database.len > 0);

    const source = try std.fs.path.joinZ(arena, &.{ site.data_dir, site.database });
    var connection = try db.open(runtime, source);
    defer connection.close();

    // Rebuilding a large database's indexes sorts more than a server's fixed SQLite memory
    // holds: the copy's temporary data goes to disk.
    try connection.exec("PRAGMA temp_store = FILE");
    try db.copy_to(&connection, path);
}

/// `DELETE FROM <table> ...`: the table.
fn table_of(comptime statement: []const u8) []const u8 {
    const prefix = "DELETE FROM ";

    comptime std.debug.assert(std.mem.startsWith(u8, statement, prefix));

    const rest = statement[prefix.len..];
    const end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;

    comptime std.debug.assert(end > 0);

    return rest[0..end];
}

pub fn same_path(path: []const u8, kept: []const u8) bool {
    std.debug.assert(kept.len > 0);
    std.debug.assert(path.len > 0);

    if (path.len != kept.len) {
        return false;
    }

    for (path, kept) |own, wanted| {
        const same = own == wanted or (own == std.fs.path.sep and wanted == '/');

        if (!same) {
            return false;
        }
    }

    return true;
}

fn slashed(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    std.debug.assert(path.len > 0);
    std.debug.assert(!std.fs.path.isAbsolute(path));

    const copy = try arena.dupe(u8, path);

    std.mem.replaceScalar(u8, copy, std.fs.path.sep, '/');

    return copy;
}

fn join(arena: std.mem.Allocator, prefix: []const u8, rest: []const u8) ![]const u8 {
    std.debug.assert(prefix.len > 0);
    std.debug.assert(rest.len > 0);

    return std.fmt.allocPrint(arena, "{s}/{s}", .{ prefix, rest });
}

test "what stays behind" {
    const site: backup.Site = .{
        .io = std.testing.io,
        .database = "publr.db",
        .data_dir = "/site/data",
        .project_dir = "/site",
    };

    try std.testing.expect(left_out(site, "publr.db-wal", "publr.db-wal", .data));
    try std.testing.expect(left_out(site, "publr.db.serve", "publr.db.serve", .data));
    try std.testing.expect(left_out(site, "backups", "backups", .data));
    try std.testing.expect(left_out(site, "plugins/incoming", "incoming", .data));
    try std.testing.expect(left_out(site, "media/.cache", ".cache", .data));
    try std.testing.expect(left_out(site, "plugins/shop/zig-out", "zig-out", .project));
    try std.testing.expect(!left_out(site, "media/a/photo.webp", "photo.webp", .data));
    try std.testing.expect(!left_out(site, "plugins/abc.wasm", "abc.wasm", .data));
    try std.testing.expect(!left_out(site, "secret.key", "secret.key", .data));
    try std.testing.expect(!left_out(site, "apps", "apps", .data));
    try std.testing.expect(!left_out(site, "buy.spec.ts", "buy.spec.ts", .tests));
    try std.testing.expect(left_out(site, "node_modules", "node_modules", .tests));

    const shared: backup.Site = .{
        .io = std.testing.io,
        .database = "publr.db",
        .data_dir = "/drive",
        .project_dir = "/drive",
    };

    const module = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.wasm";

    try std.testing.expect(left_out(shared, "apps", "apps", .data));
    try std.testing.expect(left_out(shared, "tests", "tests", .data));
    try std.testing.expect(!left_out(shared, "plugins", "plugins", .data));
    try std.testing.expect(!left_out(shared, "plugins/" ++ module, module, .data));
    try std.testing.expect(left_out(shared, "plugins/shop", "shop", .data));
    try std.testing.expect(left_out(shared, module, module, .sources));
    try std.testing.expect(!left_out(shared, "shop", "shop", .sources));
    try std.testing.expect(!left_out(shared, "media", "media", .data));
}
