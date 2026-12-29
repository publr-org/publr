//! Files put into the media folder by hand, beside the library's own: found by walking the
//! folder (never its hidden areas), read by their path, and taken into the library where
//! they lie or moved under a key.

const std = @import("std");
const files = @import("../files.zig");
const Disk = @import("disk.zig").Disk;

const Error = files.Error;

/// How deep a walk goes below the folder.
pub const depth_max: u32 = 8;
pub const path_len_max: u32 = 512;

pub const Found = struct {
    /// Relative to the folder, `/`-separated; good until the walk's next file.
    path: []const u8,
    size: u64,
};

/// Every file under the folder outside its hidden areas, one at a time: the walk holds only
/// the directories it is in and the file it is at, however many the folder keeps. Nothing
/// in the folder changes while it walks.
pub const Walk = struct {
    walker: std.Io.Dir.SelectiveWalker,
    disk: *Disk,
    path: [path_len_max]u8 = undefined,

    pub fn open(disk: *Disk, arena: std.mem.Allocator) Error!Walk {
        std.debug.assert(depth_max > 0);
        std.debug.assert(path_len_max > 0);

        return .{
            .walker = disk.root.walkSelectively(arena) catch return error.OutOfMemory,
            .disk = disk,
        };
    }

    pub fn close(walk: *Walk) void {
        std.debug.assert(walk.walker.stack.items.len <= depth_max + 1);

        walk.walker.deinit();
    }

    /// The next file, its path good until the call after; null once the folder is walked.
    pub fn next(walk: *Walk) Error!?Found {
        std.debug.assert(walk.walker.stack.items.len <= depth_max + 1);

        const io = walk.disk.io;

        while (walk.walker.next(io) catch |err| return stopped(err)) |entry| {
            if (entry.basename[0] == '.' or entry.path.len > path_len_max) {
                continue;
            }

            if (entry.kind == .directory) {
                if (entry.depth() < depth_max) {
                    walk.walker.enter(io, entry) catch |err| return stopped(err);
                }

                continue;
            }

            if (entry.kind != .file or std.mem.endsWith(u8, entry.basename, ".writing")) {
                continue;
            }

            // Dropped error: a file gone or unreadable since it was listed is not there.
            const stat = entry.dir.statFile(io, entry.basename, .{}) catch continue;
            const path = walk.path[0..entry.path.len];

            @memcpy(path, entry.path);

            if (std.fs.path.sep != '/') {
                std.mem.replaceScalar(u8, path, std.fs.path.sep, '/');
            }

            return .{
                .path = path,
                .size = stat.size,
            };
        }

        return null;
    }

    fn stopped(err: anyerror) Error {
        std.debug.assert(@intFromError(err) != 0);

        return if (err == error.OutOfMemory) error.OutOfMemory else error.Storage;
    }
};

pub fn read(
    disk: *Disk,
    allocator: std.mem.Allocator,
    path: []const u8,
    limit: u32,
) Error![]u8 {
    std.debug.assert(path.len > 0 and path.len <= path_len_max);
    std.debug.assert(limit > 0);

    const bytes = disk.root.readFileAlloc(disk.io, path, allocator, .limited(limit + 1)) catch |err|
        return switch (err) {
            error.FileNotFound => error.NotFound,
            error.StreamTooLong => error.TooLarge,
            error.OutOfMemory => error.OutOfMemory,
            else => error.Storage,
        };

    if (bytes.len > limit) {
        allocator.free(bytes);
        return error.TooLarge;
    }

    return bytes;
}

/// Moves the file at `path` to `key`, unless it is there already.
pub fn adopt(disk: *Disk, path: []const u8, key: []const u8) Error!void {
    std.debug.assert(path.len > 0 and path.len <= path_len_max);
    std.debug.assert(files.valid_key(key));

    if (std.mem.eql(u8, path, key)) {
        return;
    }

    if (std.mem.lastIndexOfScalar(u8, key, '/')) |slash| {
        disk.root.createDirPath(disk.io, key[0..slash]) catch return error.Storage;
    }

    disk.root.rename(path, disk.root, key, disk.io) catch return error.Storage;
    prune(disk, path);
}

/// Removes the directories a moved file leaves empty, innermost first.
fn prune(disk: *Disk, path: []const u8) void {
    std.debug.assert(path.len > 0);
    std.debug.assert(path[0] != '/');

    var rest = path;

    while (std.mem.lastIndexOfScalar(u8, rest, '/')) |slash| {
        rest = rest[0..slash];
        disk.root.deleteDir(disk.io, rest) catch return;
    }
}

/// Forgets a file put in by hand once the library keeps its bytes elsewhere.
pub fn remove(disk: *Disk, path: []const u8) void {
    std.debug.assert(path.len > 0 and path.len <= path_len_max);
    std.debug.assert(path[0] != '/');

    disk.root.deleteFile(disk.io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => std.log.warn("media: could not remove {s}: {t}", .{ path, err }),
    };
    prune(disk, path);
}

/// Whether a file of the library is still in the folder.
pub fn exists(disk: *Disk, key: []const u8) bool {
    std.debug.assert(key.len > 0);
    std.debug.assert(files.valid_key(key));

    _ = disk.root.statFile(disk.io, key, .{}) catch return false;

    return true;
}

test "dropped: walked without hidden areas, read, moved under a key, found gone" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    const root = try temporary.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    const media_path = try std.fs.path.join(std.testing.allocator, &.{ root, "media" });
    defer std.testing.allocator.free(media_path);

    var disk = try Disk.open(io, media_path);
    defer disk.close();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try disk.root.createDirPath(io, "Photos/Trips");
    try disk.root.writeFile(io, .{
        .sub_path = "Photos/Trips/Beach Day.JPG",
        .data = "sand",
    });
    try disk.root.writeFile(io, .{
        .sub_path = ".DS_Store",
        .data = "x",
    });
    try disk.root.writeFile(io, .{
        .sub_path = ".cache/copy.jpg",
        .data = "x",
    });

    var walk = try Walk.open(&disk, arena);
    const found = (try walk.next()).?;
    const path = try arena.dupe(u8, found.path);

    try std.testing.expectEqualStrings("Photos/Trips/Beach Day.JPG", path);
    try std.testing.expectEqual(@as(u64, 4), found.size);
    try std.testing.expect(try walk.next() == null);
    walk.close();

    const bytes = try read(&disk, arena, path, 64);

    try std.testing.expectEqualStrings("sand", bytes);
    try std.testing.expectError(error.TooLarge, read(&disk, arena, path, 2));
    try adopt(&disk, path, "2026/10/beach-day-a1b2c3.jpg");
    try std.testing.expect(exists(&disk, "2026/10/beach-day-a1b2c3.jpg"));
    try std.testing.expect(!exists(&disk, "2026/10/gone.jpg"));
    try std.testing.expectError(error.FileNotFound, disk.root.statFile(io, "Photos", .{}));
    try std.testing.expectError(
        error.NotFound,
        read(&disk, arena, "Photos/Trips/Beach Day.JPG", 64),
    );
}
