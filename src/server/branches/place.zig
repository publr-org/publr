const std = @import("std");

/// The copy every site has: the site's own folder.
pub const production = "production";
/// The name no copy may have: a host may reach the project's admin as `<project>--admin`.
pub const admin = "admin";
pub const name_len_max: u32 = 63;
/// Where the database is inside an environment's or a branch's folder.
pub const db_path = "data/publr.db";
pub const base_dir = "base";
pub const log_file = "data/serve.log";
const listed_max: u32 = 1024;

pub const Kind = enum { environment, branch };

const kind_dirs = std.enums.EnumArray(Kind, []const u8).init(.{
    .environment = "environments",
    .branch = "branches",
});

/// The folder under `data/` a kind of copy is kept in, and the path segment it is reached
/// under: `branches` or `environments`.
pub fn dir_of(kind: Kind) []const u8 {
    std.debug.assert(kind_dirs.get(kind).len > 0);

    return kind_dirs.get(kind);
}

/// The kind of copy kept in the folder `dir` under `data/`; null for any other folder.
pub fn kind_of_dir(dir: []const u8) ?Kind {
    std.debug.assert(dir.len <= 4096);

    for ([_]Kind{ .environment, .branch }) |kind| {
        if (std.mem.eql(u8, kind_dirs.get(kind), dir)) {
            return kind;
        }
    }

    return null;
}

/// A name for an environment or a branch: lowercase letters, digits and dashes, starting
/// with a letter or a digit; never `production`, which is the project itself, nor `admin`,
/// which a host may reach the project's admin as (`<project>--admin`).
pub fn valid_name(name: []const u8) bool {
    std.debug.assert(name_len_max > 0);

    if (name.len == 0 or name.len > name_len_max or name[0] == '-') {
        return false;
    }

    if (std.mem.eql(u8, name, production) or std.mem.eql(u8, name, admin)) {
        return false;
    }

    for (name) |char| {
        const lower = char >= 'a' and char <= 'z';
        const digit = char >= '0' and char <= '9';

        if (!lower and !digit and char != '-') {
            return false;
        }
    }

    return true;
}

/// `<data>/environments/<name>` or `<data>/branches/<name>`.
pub fn folder(
    arena: std.mem.Allocator,
    data_dir: []const u8,
    kind: Kind,
    name: []const u8,
) ![]const u8 {
    std.debug.assert(valid_name(name));
    std.debug.assert(data_dir.len > 0);

    return std.fs.path.join(arena, &.{ data_dir, kind_dirs.get(kind), name });
}

/// The folder of the environment or branch of that name; null when neither is there.
/// `production` is the project's own folder, `.`.
pub fn find(
    io: std.Io,
    arena: std.mem.Allocator,
    data_dir: []const u8,
    name: []const u8,
) !?[]const u8 {
    std.debug.assert(data_dir.len > 0);

    if (std.mem.eql(u8, name, production)) {
        return ".";
    }

    if (!valid_name(name)) {
        return null;
    }

    for ([_]Kind{ .branch, .environment }) |kind| {
        const path = try folder(arena, data_dir, kind, name);

        if (try is_copy(io, arena, path)) {
            return path;
        }
    }

    return null;
}

/// Whether `path` is a copy's folder: a folder alone (left over after a merge or a delete,
/// or made by hand) is not one.
pub fn is_copy(io: std.Io, arena: std.mem.Allocator, path: []const u8) !bool {
    std.debug.assert(path.len > 0);

    return exists(io, try std.fs.path.join(arena, &.{ path, db_path }));
}

pub fn exists(io: std.Io, path: []const u8) bool {
    std.debug.assert(path.len > 0);

    std.Io.Dir.cwd().access(io, path, .{}) catch return false;

    return true;
}

/// The names of the environments or branches there are, sorted; production not among them.
pub fn list(
    io: std.Io,
    arena: std.mem.Allocator,
    data_dir: []const u8,
    kind: Kind,
) ![]const []const u8 {
    std.debug.assert(data_dir.len > 0);

    const path = try std.fs.path.join(arena, &.{ data_dir, kind_dirs.get(kind) });
    var dir = std.Io.Dir.cwd().openDir(io, path, .{
        .iterate = true,
    }) catch |err| {
        return if (err == error.FileNotFound) &.{} else err;
    };
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var iterator = dir.iterate();

    while (try iterator.next(io)) |entry| {
        if (names.items.len == listed_max) {
            return error.TooManyEntries;
        }

        if (entry.kind == .directory and valid_name(entry.name)) {
            const name = try arena.dupe(u8, entry.name);

            if (try is_copy(io, arena, try std.fs.path.join(arena, &.{ path, name }))) {
                try names.append(arena, name);
            }
        }
    }

    std.mem.sort([]const u8, names.items, {}, less);
    std.debug.assert(names.items.len <= listed_max);

    return names.items;
}

fn less(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

test "names are lowercase words, never production or admin" {
    try std.testing.expect(valid_name("staging"));
    try std.testing.expect(valid_name("add-lms-2"));
    try std.testing.expect(!valid_name(""));
    try std.testing.expect(!valid_name("production"));
    try std.testing.expect(!valid_name("admin"));
    try std.testing.expect(!valid_name("-leading"));
    try std.testing.expect(!valid_name("Upper"));
    try std.testing.expect(!valid_name("../escape"));
    try std.testing.expect(!valid_name(&@as([64]u8, @splat('a'))));
}

test "copies list sorted, names find their folders, and a folder without a database is none" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    const data = try scratch.dir.realPathFileAlloc(std.testing.io, ".", arena);
    const second = try folder(arena, data, .branch, "second");
    const first = try folder(arena, data, .branch, "first");
    const io = std.testing.io;

    const stray = try folder(arena, data, .branch, "stray");

    for ([_][]const u8{ second, first }) |made| {
        const db = try std.fs.path.join(arena, &.{ made, db_path });

        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(db).?);
        try std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = db,
            .data = "",
        });
    }

    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(arena, &.{ stray, "plugins" }));
    const names = try list(io, arena, data, .branch);
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("first", names[0]);
    try std.testing.expectEqual(@as(usize, 0), (try list(io, arena, data, .environment)).len);
    try std.testing.expectEqualStrings(first, (try find(io, arena, data, "first")).?);
    try std.testing.expectEqualStrings(".", (try find(io, arena, data, "production")).?);
    try std.testing.expect(try find(io, arena, data, "missing") == null);
    try std.testing.expect(try find(io, arena, data, "stray") == null);
}
