//! Files a merge put where nothing looks. Up to 0.11.3 a merge took a site's data folder to be
//! `data/` in its project's folder; where the two are one folder, as on Cloud, the media files
//! and the plugins' modules it brought went to `data/media` and `data/plugins` inside the data
//! folder. A copy of such a site brings them along, there too.
const std = @import("std");
const db = @import("../lib/db.zig");
const files = @import("../lib/files.zig");
const deps = @import("../lib/deps.zig");
const media = @import("../store/media.zig");
const module_files = @import("sandboxed_plugins/files.zig");

/// Where they went, from the data folder.
const wrong_dir = "data";
const media_dir = "media";
const modules_dir = "plugins";

/// What each file put back is counted in.
pub const Returned = struct {
    media: u32 = 0,
    modules: u32 = 0,
};

/// Each of them moved to where it belongs in `data_dir`, as a site opens and before its
/// plugins load: a module by its name, a media file its library lists. Never over a file that
/// is there. What nothing lists (its record is in the trash, or gone) stays where it is. A
/// site without them costs one look for a folder.
///
/// Those pictures answered 404, sent to be kept for a year and without a name a CDN could be
/// told to drop. So a CDN that follows what was published (`apps/edge.zig`) is told once to
/// drop everything of the site.
pub fn put_back(
    io: std.Io,
    gpa: std.mem.Allocator,
    connection: *db.Db,
    index: *deps.Index,
    data_dir: []const u8,
) !Returned {
    std.debug.assert(data_dir.len > 0);
    std.debug.assert(connection.transaction_depth == 0);

    var returned: Returned = .{};
    const moved = move_all(io, gpa, connection, data_dir, &returned);

    // Also when a later one failed: the next opening finds these in place.
    if (returned.media > 0) {
        try index.publish_all();
    }

    try moved;

    if (returned.media + returned.modules > 0) {
        std.log.info("put back {d} media files and {d} plugin modules a merge had misplaced", .{
            returned.media,
            returned.modules,
        });
    }

    return returned;
}

fn move_all(
    io: std.Io,
    gpa: std.mem.Allocator,
    connection: *db.Db,
    data_dir: []const u8,
    returned: *Returned,
) !void {
    std.debug.assert(data_dir.len > 0);
    std.debug.assert(connection.transaction_depth == 0);

    var data = try std.Io.Dir.cwd().openDir(io, data_dir, .{});
    defer data.close(io);

    if (!try left_by_a_merge(io, data)) {
        return;
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    for (try names_in(io, arena, data, wrong_dir ++ "/" ++ modules_dir)) |name| {
        const stem = std.mem.cutSuffix(u8, name, ".wasm") orelse continue;

        if (module_files.valid_hash(stem)) {
            returned.modules += @intFromBool(try move(io, arena, data, modules_dir, name));
        }
    }

    for (try names_in(io, arena, data, wrong_dir ++ "/" ++ media_dir)) |key| {
        if (!files.valid_key(key)) {
            continue;
        }

        const row = try media.by_key(connection, arena, key) orelse continue;

        returned.media += @intFromBool(try move(io, arena, data, media_dir, key));

        // `media sync` may have marked it while its bytes were elsewhere.
        if (row.missing and try there(io, data, try join(arena, media_dir, key))) {
            try media.set_missing(connection, row.record, false);
        }
    }
}

/// Whether the data folder holds a `data/` that is no site's own: a database opened in a
/// project's folder (`--db publr.db`) has that project's data folder beside it.
fn left_by_a_merge(io: std.Io, data: std.Io.Dir) !bool {
    std.debug.assert(wrong_dir.len > 0);

    var wrong = data.openDir(io, wrong_dir, .{
        .iterate = true,
    }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    defer wrong.close(io);

    var entries = wrong.iterate();

    while (try entries.next(io)) |entry| {
        const database = std.mem.endsWith(u8, entry.name, ".db") or
            std.mem.endsWith(u8, entry.name, @import("signing_key.zig").suffix);

        if (database) {
            return false;
        }
    }

    return true;
}

/// The files under `folder`, named from it with `/`; none when there is no such folder.
/// Listed before any is moved.
fn names_in(
    io: std.Io,
    arena: std.mem.Allocator,
    data: std.Io.Dir,
    folder: []const u8,
) ![]const []const u8 {
    std.debug.assert(folder.len > 0);

    var dir = data.openDir(io, folder, .{
        .iterate = true,
    }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(io);

    var walker = try dir.walk(arena);
    defer walker.deinit();

    var found: std.ArrayList([]const u8) = .empty;

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) {
            continue;
        }

        const name = try arena.dupe(u8, entry.path);

        std.mem.replaceScalar(u8, name, std.fs.path.sep, '/');
        try found.append(arena, name);
    }

    return found.items;
}

/// `data/<folder>/<name>` moved to `<folder>/<name>` unless something is there, and the
/// folders it leaves empty removed; whether it was moved. Where the same file already has
/// both names, the wrong one goes.
fn move(
    io: std.Io,
    arena: std.mem.Allocator,
    data: std.Io.Dir,
    folder: []const u8,
    name: []const u8,
) !bool {
    std.debug.assert(name.len > 0);

    const to = try join(arena, folder, name);
    const from = try join(arena, wrong_dir, to);
    const taken = try there(io, data, to);

    if (taken and !try same_file(io, data, from, to)) {
        return false;
    }

    if (taken) {
        try data.deleteFile(io, from);
    } else {
        try data.createDirPath(io, std.fs.path.dirname(to).?);
        data.rename(from, data, to, io) catch |err| switch (err) {
            // Another process opening the site moved it first.
            error.FileNotFound => return false,
            else => return err,
        };
    }

    var emptied = std.fs.path.dirname(from);

    while (emptied) |path| : (emptied = std.fs.path.dirname(path)) {
        // Dropped error: it still holds something, and stays.
        data.deleteDir(io, path) catch break;
    }

    return !taken;
}

fn same_file(io: std.Io, data: std.Io.Dir, one: []const u8, other: []const u8) !bool {
    std.debug.assert(!std.mem.eql(u8, one, other));

    const first = try data.statFile(io, one, .{});
    const second = try data.statFile(io, other, .{});

    return first.inode == second.inode;
}

fn there(io: std.Io, data: std.Io.Dir, path: []const u8) !bool {
    std.debug.assert(path.len > 0);

    data.access(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };

    return true;
}

fn join(arena: std.mem.Allocator, folder: []const u8, name: []const u8) ![]const u8 {
    std.debug.assert(folder.len > 0 and name.len > 0);

    return std.fmt.allocPrint(arena, "{s}/{s}", .{ folder, name });
}

const Trial = struct {
    scratch: std.testing.TmpDir,
    runtime: db.Runtime,
    connection: db.Db,
    index: deps.Index,
    root: [:0]u8,

    fn init(trial: *Trial) !void {
        trial.scratch = std.testing.tmpDir(.{});
        trial.root = try trial.scratch.dir.realPathFileAlloc(io_of, ".", std.testing.allocator);
        trial.runtime = try db.Runtime.init(.{});
        trial.connection = try db.open(&trial.runtime, ":memory:");
        try db.schema.apply(&trial.connection);
        trial.index = try deps.Index.open(&trial.connection, .{});

        std.debug.assert(trial.root.len > 0);
    }

    fn deinit(trial: *Trial) void {
        std.debug.assert(trial.root.len > 0);

        trial.connection.close();
        trial.runtime.deinit();
        std.testing.allocator.free(trial.root);
        trial.scratch.cleanup();
    }

    fn write(trial: *Trial, path: []const u8, text: []const u8) !void {
        std.debug.assert(text.len > 0);

        try trial.scratch.dir.createDirPath(io_of, std.fs.path.dirname(path).?);
        try trial.scratch.dir.writeFile(io_of, .{
            .sub_path = path,
            .data = text,
        });
    }

    /// A file's record in the library, marked as `media sync` marks one without its bytes.
    fn list(trial: *Trial, record: []const u8, key: []const u8) !void {
        std.debug.assert(record.len > 0);

        try @import("../store/media/list.zig").seed_record(&trial.connection, record);
        try media.insert(&trial.connection, .{
            .record = record,
            .filename = "boats.png",
            .mime_type = "image/png",
            .size = 5,
            .width = null,
            .height = null,
            .storage_key = key,
            .hash = &module_files.hash_of("boats"),
            .private = false,
            .created_at = 1,
            .missing = true,
        });
    }

    fn put_back_all(trial: *Trial) !Returned {
        std.debug.assert(trial.connection.transaction_depth == 0);

        return put_back(
            io_of,
            std.testing.allocator,
            &trial.connection,
            &trial.index,
            trial.root,
        );
    }

    fn expect(trial: *Trial, path: []const u8, text: []const u8) !void {
        std.debug.assert(path.len > 0);

        var buffer: [64]u8 = undefined;

        try std.testing.expectEqualStrings(
            text,
            try trial.scratch.dir.readFile(io_of, path, &buffer),
        );
    }
};

const io_of = std.testing.io;

test "what a merge on Cloud misplaced is put back once, and its picture is not missing" {
    var trial: Trial = undefined;
    try trial.init();
    defer trial.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const hash = module_files.hash_of("a module");
    const module = try std.fmt.allocPrint(arena, "plugins/{s}.wasm", .{&hash});

    try trial.list("m1", "2026/12/boats-ab12.png");
    try trial.write("data/media/2026/12/boats-ab12.png", "boats");
    try trial.write(try join(arena, wrong_dir, module), "a module");

    const returned = try trial.put_back_all();

    try std.testing.expectEqual(@as(u32, 1), returned.media);
    try std.testing.expectEqual(@as(u32, 1), returned.modules);
    try trial.expect("media/2026/12/boats-ab12.png", "boats");
    try trial.expect(module, "a module");
    try std.testing.expectError(error.FileNotFound, trial.scratch.dir.access(io_of, "data", .{}));

    const row = (try media.get(&trial.connection, arena, "m1")).?;

    try std.testing.expect(!row.missing);
    try std.testing.expectEqual(Returned{}, try trial.put_back_all());
}

test "a CDN drops all of a site whose pictures came back, once" {
    var trial: Trial = undefined;
    try trial.init();
    defer trial.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try trial.index.publish(&.{"www:/"});

    // As far as the CDN's follower read before the site moved to this release.
    const before = try trial.index.published_revision();

    // A module alone was never an address a CDN keeps.
    const hash = module_files.hash_of("a module");

    try trial.write(try std.fmt.allocPrint(arena, "data/plugins/{s}.wasm", .{&hash}), "a module");
    _ = try trial.put_back_all();
    try std.testing.expect(!(try trial.index.published_since(arena, before)).reset);

    try trial.list("m1", "a/boats.png");
    try trial.write("data/media/a/boats.png", "boats");
    _ = try trial.put_back_all();
    // The pages the new release writes first.
    try trial.index.publish(&.{"www"});

    const told = try trial.index.published_since(arena, before);

    try std.testing.expect(told.reset);
    try std.testing.expect(told.revision > before);

    // The site opened again, and a next page: read on from there.
    _ = try trial.put_back_all();
    try trial.index.publish(&.{"www:/boats"});

    const after = try trial.index.published_since(arena, told.revision);

    try std.testing.expect(!after.reset);
    try std.testing.expectEqual(@as(usize, 1), after.names.len);
}

test "a misplaced file never replaces one, and one no record lists stays where it is" {
    var trial: Trial = undefined;
    try trial.init();
    defer trial.deinit();

    try trial.list("m1", "a/kept.png");
    try trial.list("m2", "a/linked.png");
    try trial.write("media/a/kept.png", "in place");
    try trial.write("data/media/a/kept.png", "misplaced");
    try trial.write("data/media/a/trashed.png", "trashed");
    try trial.write("media/a/linked.png", "one file");
    try trial.scratch.dir.hardLink(
        "media/a/linked.png",
        trial.scratch.dir,
        "data/media/a/linked.png",
        io_of,
        .{},
    );
    // Beside them, what a site on Cloud keeps there itself.
    try trial.write("data/aliases.zon", ".{}");

    try std.testing.expectEqual(Returned{}, try trial.put_back_all());
    try trial.expect("media/a/kept.png", "in place");
    try trial.expect("data/media/a/kept.png", "misplaced");
    try trial.expect("data/media/a/trashed.png", "trashed");
    try trial.expect("media/a/linked.png", "one file");
    try std.testing.expectError(
        error.FileNotFound,
        trial.scratch.dir.access(io_of, "data/media/a/linked.png", .{}),
    );
    try trial.expect("data/aliases.zon", ".{}");
}

test "a database opened in a project's folder takes nothing from that project" {
    var trial: Trial = undefined;
    try trial.init();
    defer trial.deinit();

    try trial.list("m1", "a/boats.png");
    try trial.write("data/publr.db", "the project's");
    try trial.write("data/media/a/boats.png", "the project's");

    try std.testing.expectEqual(Returned{}, try trial.put_back_all());
    try trial.expect("data/media/a/boats.png", "the project's");
}
