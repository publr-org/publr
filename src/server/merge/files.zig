//! The files a unit holds (an app's folder, a plugin's source and modules, `publr.zon`),
//! listed by path with the hash of their bytes, and the bytes kept by hash in this copy's
//! `data/merge/files/`, so any state recorded can be written back.
const std = @import("std");

pub const file_bytes_max: u32 = 32 << 20;
const entries_max: u32 = 100_000;
pub const hash_len: u32 = std.crypto.hash.sha2.Sha256.digest_length * 2;

pub const Entry = struct {
    path: []const u8,
    hash: []const u8,
};

/// The hash a state or a file's bytes are kept by.
pub fn hash_of(bytes: []const u8) [hash_len]u8 {
    std.debug.assert(bytes.len <= std.math.maxInt(u32) * 2);

    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;

    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});

    const hex = std.fmt.bytesToHex(digest, .lower);

    std.debug.assert(hex.len == hash_len);

    return hex;
}

/// Every file under `root` in `folder` (a folder or one file), but what a build leaves
/// (hidden names, `zig-out`), by path from `folder`, sorted, each kept in `blobs`.
pub fn listing(
    io: std.Io,
    arena: std.mem.Allocator,
    folder: []const u8,
    root: []const u8,
    blobs: []const u8,
) ![]const Entry {
    std.debug.assert(folder.len > 0 and root.len > 0);

    var found: std.ArrayList(Entry) = .empty;
    const whole = try std.fs.path.join(arena, &.{ folder, root });
    var dir = std.Io.Dir.cwd().openDir(io, whole, .{
        .iterate = true,
    }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        error.NotDir => {
            try found.append(arena, try keep(io, arena, folder, root, blobs));
            return found.items;
        },
        else => return err,
    };
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        if (found.items.len == entries_max) {
            return error.TooManyFiles;
        }

        if (built(entry.basename)) {
            if (entry.kind == .directory) {
                walker.leave(io);
            }

            continue;
        }

        if (entry.kind == .file) {
            const path = try std.fs.path.join(arena, &.{ root, entry.path });

            try found.append(arena, try keep(io, arena, folder, path, blobs));
        }
    }

    std.mem.sort(Entry, found.items, {}, less);

    return found.items;
}

/// One file hashed as it is read, a chunk at a time, and copied into `blobs` under its hash:
/// its bytes are never held whole, so a copy of many large files lists in little memory.
pub fn keep(
    io: std.Io,
    arena: std.mem.Allocator,
    folder: []const u8,
    path: []const u8,
    blobs: []const u8,
) !Entry {
    std.debug.assert(path.len > 0);

    const cwd = std.Io.Dir.cwd();
    const whole = try std.fs.path.join(arena, &.{ folder, path });
    const file = try cwd.openFile(io, whole, .{});
    defer file.close(io);

    var buffer: [64 << 10]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var chunk: [64 << 10]u8 = undefined;
    var total: u64 = 0;

    while (true) {
        const len = try reader.interface.readSliceShort(&chunk);

        if (len == 0) {
            break;
        }

        total += len;

        if (total > file_bytes_max) {
            return error.FileTooBig;
        }

        hasher.update(chunk[0..len]);
    }

    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;

    hasher.final(&digest);

    const hash = try arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
    const kept = try std.fs.path.join(arena, &.{ blobs, hash });

    std.debug.assert(hash.len == hash_len);

    cwd.access(io, kept, .{}) catch {
        try cwd.createDirPath(io, blobs);
        try cwd.copyFile(whole, cwd, kept, io, .{});
    };

    return .{
        .path = path,
        .hash = hash,
    };
}

/// The file at `path` made what was kept under `hash`, copied from the store whole.
pub fn restore(
    io: std.Io,
    arena: std.mem.Allocator,
    blobs: []const u8,
    hash: []const u8,
    path: []const u8,
) !void {
    std.debug.assert(hash.len == hash_len);

    const cwd = std.Io.Dir.cwd();
    const kept = try std.fs.path.join(arena, &.{ blobs, hash });

    cwd.access(io, kept, .{}) catch return error.MissingFile;
    try cwd.createDirPath(io, std.fs.path.dirname(path).?);
    try cwd.copyFile(kept, cwd, path, io, .{});
}

/// The bytes kept under their hash, once.
pub fn store(
    io: std.Io,
    arena: std.mem.Allocator,
    blobs: []const u8,
    hash: []const u8,
    bytes: []const u8,
) !void {
    std.debug.assert(hash.len == hash_len);

    const path = try std.fs.path.join(arena, &.{ blobs, hash });

    std.Io.Dir.cwd().access(io, path, .{}) catch {
        try std.Io.Dir.cwd().createDirPath(io, blobs);
        try std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = path,
            .data = bytes,
        });
    };
}

/// What was kept under `hash`; `MissingFile` when this copy never kept it.
pub fn load(io: std.Io, arena: std.mem.Allocator, blobs: []const u8, hash: []const u8) ![]const u8 {
    std.debug.assert(hash.len == hash_len);

    const path = try std.fs.path.join(arena, &.{ blobs, hash });
    const limit: std.Io.Limit = .limited(file_bytes_max);

    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, limit) catch |err| switch (err) {
        error.FileNotFound => error.MissingFile,
        else => err,
    };
}

/// The files under `root` made what `wanted` lists: each written from the kept bytes, and
/// any other file there (but what a build leaves) removed.
pub fn write(
    io: std.Io,
    arena: std.mem.Allocator,
    folder: []const u8,
    root: []const u8,
    blobs: []const u8,
    wanted: []const Entry,
) !void {
    std.debug.assert(folder.len > 0 and root.len > 0);

    const cwd = std.Io.Dir.cwd();
    const present = try listing(io, arena, folder, root, blobs);

    for (present) |entry| {
        if (find(wanted, entry.path) == null) {
            try cwd.deleteFile(io, try std.fs.path.join(arena, &.{ folder, entry.path }));
        }
    }

    for (wanted) |entry| {
        const kept = find(present, entry.path);

        if (kept != null and std.mem.eql(u8, kept.?.hash, entry.hash)) {
            continue;
        }

        try restore(
            io,
            arena,
            blobs,
            entry.hash,
            try std.fs.path.join(arena, &.{ folder, entry.path }),
        );
    }
}

pub fn find(entries: []const Entry, path: []const u8) ?Entry {
    std.debug.assert(path.len > 0);

    for (entries) |entry| {
        if (std.mem.eql(u8, entry.path, path)) {
            return entry;
        }
    }

    return null;
}

fn built(basename: []const u8) bool {
    std.debug.assert(basename.len > 0);

    return basename[0] == '.' or std.mem.eql(u8, basename, "zig-out");
}

fn less(_: void, left: Entry, right: Entry) bool {
    return std.mem.lessThan(u8, left.path, right.path);
}

test "files are listed by path and hash, written back from what was kept, and extras go" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    const io = std.testing.io;
    const folder = try scratch.dir.realPathFileAlloc(io, ".", arena);
    const blobs = try std.fs.path.join(arena, &.{ folder, "blobs" });

    try scratch.dir.createDirPath(io, "apps/www/pages");
    try scratch.dir.writeFile(io, .{
        .sub_path = "apps/www/app.zon",
        .data = ".{}",
    });
    try scratch.dir.writeFile(io, .{
        .sub_path = "apps/www/pages/index.ptsx",
        .data = "one",
    });
    try scratch.dir.createDirPath(io, "apps/www/.cache");
    try scratch.dir.writeFile(io, .{
        .sub_path = "apps/www/.cache/x",
        .data = "junk",
    });

    const before = try listing(io, arena, folder, "apps/www", blobs);
    try std.testing.expectEqual(@as(usize, 2), before.len);
    try std.testing.expectEqualStrings("apps/www/app.zon", before[0].path);

    try scratch.dir.writeFile(io, .{
        .sub_path = "apps/www/pages/index.ptsx",
        .data = "two",
    });
    try scratch.dir.writeFile(io, .{
        .sub_path = "apps/www/pages/new.ptsx",
        .data = "new",
    });
    try write(io, arena, folder, "apps/www", blobs, before);

    const after = try listing(io, arena, folder, "apps/www", blobs);
    try std.testing.expectEqual(@as(usize, 2), after.len);
    try std.testing.expectEqualStrings(before[1].hash, after[1].hash);
    try std.testing.expectError(error.MissingFile, load(io, arena, blobs, &hash_of("none")));
    const none = try listing(io, arena, folder, "apps/x", blobs);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}
