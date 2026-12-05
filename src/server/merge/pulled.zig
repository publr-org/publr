//! The live site's changes pulled into a copy: `publr pull` in a folder that is a copy of a
//! site elsewhere (`.publr/clone.json`), with work of its own not yet sent, puts the site as
//! it is now in `.publr/pulled/` and merges it here three ways against the copy's base
//! (`.publr/base/`: the site as the copy last took it), keeping the copy's work. To the merge
//! it is a branch named `pulled`, made from the copy and based on the copy's base, so what
//! both changed is settled on the copy's own review (`/admin/merge/pulled`). Once all of it
//! is in, the copy's base becomes what was pulled and the folder goes.
const std = @import("std");
const public = @import("../../publr/operations/branch.zig");

const Entry = public.Entry;
const Located = public.Located;

/// The branch name the pulled site goes by in the copy's merge.
pub const name = "pulled";
/// Where a copy keeps the site as pulled, and its base, from the copy's folder.
pub const folder = ".publr/pulled";
pub const base = ".publr/base";
/// What the copy's base held before it moved, while it moves.
const base_before = ".publr/base-before";
const database = "data/publr.db";

/// The copy's review of what was pulled.
pub const review_path = "/admin/merge/" ++ name;

/// The pulled side of the copy in `root`, a copy of `site`, merged into the copy `into`
/// (the one answering); null when nothing waits pulled.
pub fn located(
    io: std.Io,
    arena: std.mem.Allocator,
    root: []const u8,
    site: []const u8,
    into: []const u8,
) !?Located {
    std.debug.assert(root.len > 0 and site.len > 0 and into.len > 0);

    const cwd = std.Io.Dir.cwd();
    const pulled_folder = try std.fs.path.join(arena, &.{ root, folder });
    const base_folder = try std.fs.path.join(arena, &.{ root, base });
    const pulled_database = try std.fs.path.join(arena, &.{ pulled_folder, database });
    const base_database = try std.fs.path.join(arena, &.{ base_folder, database });

    for ([_][]const u8{ pulled_database, base_database }) |path| {
        cwd.access(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
    }

    const stat = try cwd.statFile(io, pulled_database, .{});
    const entry: Entry = .{
        .name = name,
        .title = site,
        .kind = .branch,
        .live = true,
        .from = into,
        .created_at_ms = @intCast(@divFloor(stat.mtime.nanoseconds, std.time.ns_per_ms)),
        .review = review_path,
    };

    return .{
        .entry = entry,
        .folder = try cwd.realPathFileAlloc(io, pulled_folder, arena),
        .db_path = try cwd.realPathFileAlloc(io, pulled_database, arena),
        .base = try cwd.realPathFileAlloc(io, base_folder, arena),
    };
}

/// All of what was pulled is in the copy in `root`: its base becomes the site as pulled
/// (without media, which stays once, in the copy), and the pulled folder goes.
pub fn finish(io: std.Io, arena: std.mem.Allocator, root: []const u8) !void {
    std.debug.assert(root.len > 0);

    const cwd = std.Io.Dir.cwd();
    const pulled_folder = try std.fs.path.join(arena, &.{ root, folder });
    const base_folder = try std.fs.path.join(arena, &.{ root, base });
    const before = try std.fs.path.join(arena, &.{ root, base_before });

    try cwd.deleteTree(io, before);
    try cwd.rename(base_folder, cwd, before, io);
    try cwd.rename(pulled_folder, cwd, base_folder, io);
    try keep_only_database(io, arena, base_folder);
    try cwd.deleteTree(io, before);
}

/// Everything in a base's data folder but its database (with its journal): media stays
/// once, in the copy.
fn keep_only_database(io: std.Io, arena: std.mem.Allocator, base_folder: []const u8) !void {
    std.debug.assert(base_folder.len > 0);

    const data = try std.fs.path.join(arena, &.{ base_folder, "data" });
    var dir = try std.Io.Dir.cwd().openDir(io, data, .{
        .iterate = true,
    });
    defer dir.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    var iterator = dir.iterate();

    while (try iterator.next(io)) |item| {
        if (!std.mem.startsWith(u8, item.name, std.fs.path.basename(database))) {
            try names.append(arena, try arena.dupe(u8, item.name));
        }
    }

    for (names.items) |item| {
        try dir.deleteTree(io, item);
    }
}

test "what was pulled becomes the copy's base, without its media" {
    const io = std.testing.io;
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    for ([_][]const u8{ base ++ "/" ++ database, folder ++ "/" ++ database }) |path| {
        try scratch.dir.createDirPath(io, std.fs.path.dirname(path).?);
        try scratch.dir.writeFile(io, .{
            .sub_path = path,
            .data = path,
        });
    }

    try scratch.dir.createDirPath(io, folder ++ "/data/media/2026");

    const root = try scratch.dir.realPathFileAlloc(io, ".", arena);
    const found = (try located(io, arena, root, "https://shop.example", "production")).?;

    try std.testing.expectEqualStrings(name, found.entry.name);
    try std.testing.expect(found.entry.kind == .branch and found.entry.live);
    try std.testing.expect(std.mem.endsWith(u8, found.base, base));

    try finish(io, arena, root);

    const text = try scratch.dir.readFileAlloc(io, base ++ "/" ++ database, arena, .limited(64));

    try std.testing.expectEqualStrings(folder ++ "/" ++ database, text);
    try std.testing.expectError(error.FileNotFound, scratch.dir.access(io, folder, .{}));
    try std.testing.expectError(
        error.FileNotFound,
        scratch.dir.access(io, base ++ "/data/media", .{}),
    );
    try std.testing.expect(try located(io, arena, root, "https://shop.example", "live") == null);
}
