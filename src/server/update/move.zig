//! Work prepared on a computer for a newer Publr (`publr push` from an upgraded clone): the
//! site's apps and its own plugins as that release needs them. It waits in
//! `<data>/updates/move/` until the site's owner starts the update; the release then checks
//! it on a copy (`site_check.zig`) and takes it in as it takes the site over, or nothing
//! changes. Content goes up as a branch, as ever.

const std = @import("std");
const backup = @import("../gate/backup.zig");
const state = @import("state.zig");
const release = @import("../../model/release.zig");

pub const bytes_max: u64 = 128 << 20;
pub const archive_name = "move.tar.gz";
const folder_name = "move";
const about_name = "publr-site.json";
const about_bytes_max: u32 = 64 << 10;
const copy_buffer_bytes: u32 = 64 << 10;
const files_max: u32 = 1 << 18;
const taken_name = "moved.json";
const ready_name = "ready";
pub const apps = "apps";
pub const plugins = "plugins";

/// What the archive says of itself, first in it.
pub const About = struct {
    /// The release the work was prepared for and checked with.
    publr: []const u8 = "",
    /// Who sent it: the device's name.
    by: []const u8 = "",
    at_ms: i64 = 0,
    /// The site's apps as they were when it was sent (`digest_of`): others since mean the
    /// work was made on older ones.
    apps_were: []const u8 = "",
};

/// What the last update that took prepared work in left: its release, for a step back to
/// put the apps before it back.
pub const Taken = struct {
    publr: []const u8,
};

pub fn folder(arena: std.mem.Allocator, db_path: []const u8) ![]const u8 {
    std.debug.assert(db_path.len > 0);

    return std.fs.path.join(arena, &.{ try state.updates_dir(arena, db_path), folder_name });
}

pub fn archive(arena: std.mem.Allocator, db_path: []const u8) ![]const u8 {
    std.debug.assert(db_path.len > 0);

    return std.fs.path.join(arena, &.{ try state.updates_dir(arena, db_path), archive_name });
}

/// The work waiting; null when none does.
pub fn waiting(io: std.Io, arena: std.mem.Allocator, db_path: []const u8) !?About {
    std.debug.assert(db_path.len > 0);

    const path = try std.fs.path.join(arena, &.{ try folder(arena, db_path), about_name });
    const cwd = std.Io.Dir.cwd();
    const text = cwd.readFileAlloc(io, path, arena, .limited(about_bytes_max)) catch |err| {
        return if (err == error.FileNotFound) null else err;
    };

    // JSON at the edge: what the archive said of itself, as `arrived` kept it.
    return try std.json.parseFromSliceLeaky(About, arena, text, .{
        .ignore_unknown_fields = true,
    });
}

/// The archive received whole: unpacked in place of what waited before. Refused when it
/// names no release newer than this one, or holds anything but apps and plugins.
pub fn arrived(site: backup.Site, arena: std.mem.Allocator, db_path: []const u8, sent: struct {
    running: []const u8,
    by: []const u8,
    at_ms: i64,
}) !About {
    std.debug.assert(sent.running.len > 0);
    std.debug.assert(sent.at_ms > 0);

    const io = site.io;
    const cwd = std.Io.Dir.cwd();
    const into = try folder(arena, db_path);
    const packed_path = try archive(arena, db_path);

    // Dropped error: said; the next work sent is written over it.
    defer cwd.deleteFile(io, packed_path) catch |err| {
        std.log.warn("removing {s}: {t}", .{ packed_path, err });
    };

    try cwd.deleteTree(io, into);
    // Dropped error: said; the refusal itself is what the sender is told.
    errdefer cwd.deleteTree(io, into) catch |err| {
        std.log.warn("removing {s}: {t}", .{ into, err });
    };
    try cwd.createDirPath(io, into);

    var about = try unpack(io, arena, packed_path, into);

    if (!release.newer(sent.running, about.publr)) {
        return error.NotNewer;
    }

    about.by = sent.by;
    about.at_ms = sent.at_ms;
    about.apps_were = try digest_of(io, arena, try apps_of(arena, site));

    // JSON at the edge: kept beside the work, read by `waiting`.
    const text = try std.json.Stringify.valueAlloc(arena, about, .{});

    try cwd.writeFile(io, .{
        .sub_path = try std.fs.path.join(arena, &.{ into, about_name }),
        .data = text,
    });

    return about;
}

fn unpack(
    io: std.Io,
    arena: std.mem.Allocator,
    packed_path: []const u8,
    into: []const u8,
) !About {
    std.debug.assert(into.len > 0);

    const cwd = std.Io.Dir.cwd();
    var file = try cwd.openFile(io, packed_path, .{});
    defer file.close(io);
    var file_buffer: [copy_buffer_bytes]u8 = undefined;
    var file_reader = file.reader(io, &file_buffer);
    const window = try std.heap.page_allocator.alloc(u8, std.compress.flate.max_window_len);
    defer std.heap.page_allocator.free(window);
    var decompress: std.compress.flate.Decompress = .init(&file_reader.interface, .gzip, window);
    var name_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var entries: std.tar.Iterator = .init(&decompress.reader, .{
        .file_name_buffer = &name_buffer,
        .link_name_buffer = &link_buffer,
    });
    const first = try entries.next() orelse return error.NotPreparedWork;
    const named = first.kind == .file and std.mem.eql(u8, first.name, about_name);

    if (!named or first.size > about_bytes_max) {
        return error.NotPreparedWork;
    }

    var said: std.Io.Writer.Allocating = .init(arena);

    try entries.streamRemaining(first, &said.writer);

    // JSON at the edge: what the archive says of itself.
    const about = std.json.parseFromSliceLeaky(About, arena, said.written(), .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| return if (err == error.OutOfMemory) err else error.NotPreparedWork;
    var count: u32 = 0;
    var bytes: u64 = 0;

    while (try entries.next()) |entry| : (count += 1) {
        bytes += entry.size;

        if (entry.kind == .sym_link or !takes(entry.name) or count == files_max or
            bytes > bytes_max * 4)
        {
            return error.NotPreparedWork;
        }

        const target = try std.fs.path.join(arena, &.{ into, entry.name });

        if (entry.kind == .directory) {
            try cwd.createDirPath(io, target);
            continue;
        }

        try cwd.createDirPath(io, std.fs.path.dirname(target).?);

        var out = try cwd.createFile(io, target, .{});
        defer out.close(io);
        var out_buffer: [copy_buffer_bytes]u8 = undefined;
        var writer = out.writer(io, &out_buffer);

        try entries.streamRemaining(entry, &writer.interface);
        try writer.interface.flush();
    }

    return about;
}

/// `apps/...` and `plugins/<name>.wasm`, with no part that climbs out.
fn takes(name: []const u8) bool {
    if (name.len == 0 or name[0] == '/' or std.mem.indexOfScalar(u8, name, '\\') != null) {
        return false;
    }

    std.debug.assert(name.len > 0);

    var parts = std.mem.splitScalar(u8, std.mem.trimEnd(u8, name, "/"), '/');
    const top = parts.first();

    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) {
            return false;
        }
    }

    return std.mem.eql(u8, top, apps) or std.mem.eql(u8, top, plugins);
}

pub fn apps_of(arena: std.mem.Allocator, site: backup.Site) ![]const u8 {
    std.debug.assert(site.project_dir.len > 0);

    return std.fs.path.join(arena, &.{ site.project_dir, apps });
}

/// Every file under `path`, its name and its bytes, as one hash; a folder not there is one
/// with no files. What a build leaves in an app (`.interactive`) is not the app's.
pub fn digest_of(io: std.Io, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    std.debug.assert(path.len > 0);

    const Sha256 = std.crypto.hash.sha2.Sha256;
    var names: std.ArrayList([]const u8) = .empty;
    var whole: Sha256 = .init(.{});

    if (std.Io.Dir.cwd().openDir(io, path, .{
        .iterate = true,
    })) |opened| {
        var dir = opened;
        defer dir.close(io);
        var walker = try dir.walk(arena);
        defer walker.deinit();

        while (try walker.next(io)) |entry| {
            if (entry.kind == .directory and entry.basename[0] == '.') {
                walker.leave(io);
                continue;
            }

            if (entry.kind == .file and entry.basename[0] != '.') {
                try names.append(arena, try arena.dupe(u8, entry.path));
            }
        }

        std.mem.sort([]const u8, names.items, {}, earlier);

        for (names.items) |name| {
            const limit: std.Io.Limit = .limited(@intCast(bytes_max));
            const data = try dir.readFileAlloc(io, name, std.heap.page_allocator, limit);
            defer std.heap.page_allocator.free(data);
            var one: [Sha256.digest_length]u8 = undefined;

            Sha256.hash(data, &one, .{});
            whole.update(name);
            whole.update(&.{0});
            whole.update(&one);
        }
    } else |err| {
        if (err != error.FileNotFound) {
            return err;
        }
    }

    var digest: [Sha256.digest_length]u8 = undefined;

    whole.final(&digest);

    return arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

fn earlier(_: void, left: []const u8, right: []const u8) bool {
    std.debug.assert(left.len > 0);
    std.debug.assert(right.len > 0);

    return std.mem.lessThan(u8, left, right);
}

/// `project_dir`'s apps replaced by the ones in `from` (a folder holding `apps/`); none
/// there leaves them as they are. The new ones are laid beside them and renamed into place.
pub fn lay_apps(
    io: std.Io,
    arena: std.mem.Allocator,
    project_dir: []const u8,
    from: []const u8,
) !void {
    std.debug.assert(project_dir.len > 0);
    std.debug.assert(from.len > 0);

    const cwd = std.Io.Dir.cwd();
    const source = try std.fs.path.join(arena, &.{ from, apps });

    cwd.access(io, source, .{}) catch |err| {
        return if (err == error.FileNotFound) {} else err;
    };

    const own = try std.fs.path.join(arena, &.{ project_dir, apps });
    const next = try std.fs.path.join(arena, &.{ project_dir, ".apps.next" });
    const last = try std.fs.path.join(arena, &.{ project_dir, ".apps.last" });

    try cwd.deleteTree(io, next);
    try cwd.deleteTree(io, last);
    try copy_tree(io, arena, source, next);

    const had = if (cwd.rename(own, cwd, last, io)) |_| true else |err| switch (err) {
        error.FileNotFound => false,
        else => return err,
    };

    cwd.rename(next, cwd, own, io) catch |err| {
        if (had) {
            try cwd.rename(last, cwd, own, io);
        }

        return err;
    };
    try cwd.deleteTree(io, last);
}

fn copy_tree(io: std.Io, arena: std.mem.Allocator, from: []const u8, to: []const u8) !void {
    std.debug.assert(from.len > 0);
    std.debug.assert(to.len > 0);

    const cwd = std.Io.Dir.cwd();

    try cwd.createDirPath(io, to);

    var source = try cwd.openDir(io, from, .{
        .iterate = true,
    });
    defer source.close(io);
    var target = try cwd.openDir(io, to, .{});
    defer target.close(io);
    var walker = try source.walk(arena);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => try target.createDirPath(io, entry.path),
            .file => try source.copyFile(entry.path, target, entry.path, io, .{}),
            else => {},
        }
    }
}

/// The update to `to` checked the work and goes ahead: its first start takes it in.
pub fn ready(io: std.Io, arena: std.mem.Allocator, db_path: []const u8, to: []const u8) !void {
    std.debug.assert(to.len > 0);

    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(arena, &.{ try folder(arena, db_path), ready_name }),
        .data = to,
    });
}

/// The checked work `version`'s first start takes in, its folder; null when none is.
pub fn checked(
    io: std.Io,
    arena: std.mem.Allocator,
    db_path: []const u8,
    version: []const u8,
) !?[]const u8 {
    std.debug.assert(version.len > 0);

    const at = try folder(arena, db_path);
    const path = try std.fs.path.join(arena, &.{ at, ready_name });
    const cwd = std.Io.Dir.cwd();
    const text = cwd.readFileAlloc(io, path, arena, .limited(about_bytes_max)) catch |err| {
        return if (err == error.FileNotFound) null else err;
    };

    return if (std.mem.eql(u8, text, version)) at else null;
}

/// The work taken in: gone, and noted for a step back.
pub fn take(io: std.Io, arena: std.mem.Allocator, db_path: []const u8, to: []const u8) !void {
    std.debug.assert(to.len > 0);

    const cwd = std.Io.Dir.cwd();
    const updates = try state.updates_dir(arena, db_path);
    // JSON at the edge: a note of the update, read by a step back.
    const text = try std.json.Stringify.valueAlloc(arena, Taken{
        .publr = to,
    }, .{});

    try cwd.writeFile(io, .{
        .sub_path = try std.fs.path.join(arena, &.{ updates, taken_name }),
        .data = text,
    });
    try cwd.deleteTree(io, try folder(arena, db_path));
}

/// Whether the update to `to` brought apps of its own, which a step back puts back; asked
/// once.
pub fn took(io: std.Io, arena: std.mem.Allocator, db_path: []const u8, to: []const u8) !bool {
    std.debug.assert(to.len > 0);

    const updates = try state.updates_dir(arena, db_path);
    const path = try std.fs.path.join(arena, &.{ updates, taken_name });
    const cwd = std.Io.Dir.cwd();
    const text = cwd.readFileAlloc(io, path, arena, .limited(about_bytes_max)) catch |err| {
        return if (err == error.FileNotFound) false else err;
    };
    // JSON at the edge: the note `take` wrote.
    const taken = try std.json.parseFromSliceLeaky(Taken, arena, text, .{
        .ignore_unknown_fields = true,
    });

    return std.mem.eql(u8, taken.publr, to);
}

/// The note gone, once a step back put the apps before back.
pub fn forget_taken(io: std.Io, arena: std.mem.Allocator, db_path: []const u8) !void {
    std.debug.assert(db_path.len > 0);

    const updates = try state.updates_dir(arena, db_path);

    try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(arena, &.{ updates, taken_name }));
}

test "prepared work holds apps and plugins, nothing that climbs out" {
    try std.testing.expect(takes("apps/www/content/index.publr"));
    try std.testing.expect(takes("plugins/kontakt.wasm"));
    try std.testing.expect(takes("apps/"));
    try std.testing.expect(!takes("data/publr.db"));
    try std.testing.expect(!takes("apps/../data/publr.db"));
    try std.testing.expect(!takes("/etc/passwd"));
    try std.testing.expect(!takes(""));
}

test "a site's apps replaced whole; their hash follows every name and byte" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var place = std.testing.tmpDir(.{});
    defer place.cleanup();
    const io = std.testing.io;
    const root = try place.dir.realPathFileAlloc(io, ".", arena);

    try place.dir.createDirPath(io, "site/apps/www");
    try place.dir.createDirPath(io, "move/apps/www");
    try place.dir.writeFile(io, .{
        .sub_path = "site/apps/www/old.publr",
        .data = "old",
    });
    try place.dir.writeFile(io, .{
        .sub_path = "move/apps/www/new.publr",
        .data = "new",
    });

    const site = try std.fs.path.join(arena, &.{ root, "site" });
    const own = try std.fs.path.join(arena, &.{ site, apps });
    const before = try digest_of(io, arena, own);

    try lay_apps(io, arena, site, try std.fs.path.join(arena, &.{ root, "move" }));
    try std.testing.expectError(
        error.FileNotFound,
        place.dir.access(io, "site/apps/www/old.publr", .{}),
    );
    try place.dir.access(io, "site/apps/www/new.publr", .{});
    try std.testing.expect(!std.mem.eql(u8, before, try digest_of(io, arena, own)));

    const none = try std.fs.path.join(arena, &.{ root, "nothing" });

    try lay_apps(io, arena, site, none);
    try place.dir.access(io, "site/apps/www/new.publr", .{});
}
