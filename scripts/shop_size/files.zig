//! The catalog's images put in the site's media folder, then taken in with one `media sync`
//! (queued work takes the rest, `--check` says how many are still on their way), and every
//! file's id read back by its path. A PNG named `.jpg` (lapkop has them) is given its own
//! extension on the way in, as an agent cleaning the export would.
const std = @import("std");
const steps = @import("steps.zig");
const records = @import("records.zig");

const Allocator = std.mem.Allocator;

/// How long the queued work may take to take every file in.
const sync_seconds_max: u32 = 1800;
const png_signature = "\x89PNG";

/// The site's (or the branch's) `data/media`: where files dropped by hand are found.
pub fn media_folder(run: *const steps.Run) ![]const u8 {
    std.debug.assert(run.site.folder.len > 0);
    std.debug.assert(std.fs.path.isAbsolute(run.site.folder));

    const database = run.database();

    return std.fs.path.join(run.arena, &.{ std.fs.path.dirname(database).?, "media" });
}

/// Copies `<catalog>/media/*` into the site's media folder; answers the files renamed, by
/// their catalog path.
pub fn copy(run: *steps.Run, catalog_folder: []const u8) !records.Ids {
    std.debug.assert(catalog_folder.len > 0);
    std.debug.assert(run.open != null);

    const io = run.io;
    const from_path = try std.fs.path.join(run.arena, &.{ catalog_folder, "media" });
    var from = try std.Io.Dir.cwd().openDir(io, from_path, .{
        .iterate = true,
    });
    defer from.close(io);
    var into = try std.Io.Dir.cwd().createDirPathOpen(io, try media_folder(run), .{});
    defer into.close(io);
    var walker = try from.walk(run.arena);
    defer walker.deinit();
    var renamed: records.Ids = .empty;

    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) {
            try into.createDirPath(io, entry.path);
            continue;
        }

        const path = try run.arena.dupe(u8, entry.path);
        const target = try target_of(run.arena, io, from, path);

        if (target.ptr != path.ptr) {
            try renamed.put(run.arena, path, target);
        }

        try std.Io.Dir.copyFile(from, path, into, target, io, .{});
    }

    std.debug.assert(renamed.count() < 1 << 30);

    return renamed;
}

fn target_of(arena: Allocator, io: std.Io, from: std.Io.Dir, path: []const u8) ![]const u8 {
    std.debug.assert(path.len > 0);
    std.debug.assert(png_signature.len == 4);

    if (!std.mem.endsWith(u8, path, ".jpg")) {
        return path;
    }

    var head: [4]u8 = undefined;
    var file = try from.openFile(io, path, .{});
    defer file.close(io);
    const read = try file.readPositionalAll(io, &head, 0);

    if (read < head.len or !std.mem.eql(u8, &head, png_signature)) {
        return path;
    }

    return std.fmt.allocPrint(arena, "{s}.png", .{path[0 .. path.len - 4]});
}

const Synced = struct {
    added: u32 = 0,
    queued: u32 = 0,
};

/// One `media sync`, then `media sync --check true` every two seconds until nothing is
/// queued: the time the step takes is the time every file took to come in.
pub fn sync(run: *steps.Run) !void {
    std.debug.assert(run.open != null);
    std.debug.assert(sync_seconds_max > 0);

    const first = try run.call(&.{ "media", "sync" });
    var synced = parse(run.arena, first.stdout) orelse
        return run.fail("media sync answered neither added nor queued");
    var waited: u32 = 0;

    while (synced.queued > 0) : (waited += 2) {
        if (waited > sync_seconds_max) {
            return run.fail("media sync still had files queued");
        }

        try std.Io.sleep(run.io, .fromSeconds(2), .awake);

        const checked = try run.call(&.{ "media", "sync", "--check", "true" });

        synced = parse(run.arena, checked.stdout) orelse
            return run.fail("media sync --check answered no queued count");
    }
}

fn parse(arena: Allocator, answer: []const u8) ?Synced {
    std.debug.assert(answer.len < 1 << 30);
    std.debug.assert(answer.len == 0 or answer[0] != 0);

    return std.json.parseFromSliceLeaky(Synced, arena, answer, .{
        .ignore_unknown_fields = true,
    }) catch null;
}

/// Every file in the library by its path (`media list`, a page at a time), in the open step.
pub fn ids(run: *steps.Run) !records.Ids {
    std.debug.assert(run.open != null);
    std.debug.assert(records.page_size > 0);

    var found: records.Ids = .empty;
    var offset: u32 = 0;

    while (true) : (offset += records.page_size) {
        const answer = try run.call(&.{
            "media",    "list",                                              "--limit", "200",
            "--offset", try std.fmt.allocPrint(run.arena, "{d}", .{offset}),
        });
        const page = std.json.parseFromSliceLeaky(Listed, run.arena, answer.stdout, .{
            .ignore_unknown_fields = true,
        }) catch return run.fail("media list answered no items");

        for (page.items) |item| try found.put(run.arena, item.key, item.id);

        if (page.items.len < records.page_size) {
            break;
        }
    }

    std.debug.assert(offset % records.page_size == 0);

    return found;
}

const Listed = struct {
    items: []const struct {
        id: []const u8,
        key: []const u8,
    },
};
