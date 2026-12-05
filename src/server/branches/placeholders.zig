//! A clone sent up without the media files it only held placeholders for (`publr push`, the
//! bundle's `placeholders`), or without its media at all: the branch's media comes from
//! production as any copy's does from its base (`copy.zig`), each file linked, never copied.
//! A placeholder never stands in for a live file, so the branch's pages show the real ones.
const std = @import("std");
const files = @import("../../publr/files.zig");
const copy = @import("copy.zig");

const media_dir = "data/media";

/// The branch at `target` with production's media: each named placeholder taken away, then
/// every file of production's media the branch does not hold linked into it. A key no file
/// may have is skipped; a file production no longer has stays missing, as production shows
/// it. Answers how many files were linked.
pub fn fill(
    io: std.Io,
    arena: std.mem.Allocator,
    production_data: []const u8,
    target: []const u8,
    keys: []const []const u8,
) !u32 {
    std.debug.assert(production_data.len > 0);
    std.debug.assert(target.len > 0);

    const cwd = std.Io.Dir.cwd();
    const media = try std.fs.path.join(arena, &.{ target, media_dir });

    for (keys) |key| {
        if (!files.valid_key(key)) {
            continue;
        }

        const placeholder = try std.fs.path.join(arena, &.{ media, key });

        cwd.deleteFile(io, placeholder) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    const from = try std.fs.path.join(arena, &.{ production_data, "media" });

    return copy.link_folder(io, arena, from, media, "media");
}

test "a branch takes production's media for its placeholders and what it lacks, linked" {
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const io = std.testing.io;
    const root = try scratch.dir.realPathFileAlloc(io, ".", arena);
    const written = [_][2][]const u8{
        .{ "data/media/2026/11/cake-ab12.webp", "the live picture" },
        .{ "data/media/2026/11/tart-ef56.webp", "another" },
        .{ "data/branches/recipes/data/media/2026/11/cake-ab12.webp", "placeholder" },
        .{ "data/branches/recipes/data/media/2026/11/pie-0a0b.webp", "the branch's own" },
    };

    for (written) |file| {
        try scratch.dir.createDirPath(io, std.fs.path.dirname(file[0]).?);
        try scratch.dir.writeFile(io, .{
            .sub_path = file[0],
            .data = file[1],
        });
    }

    const production_data = try std.fs.path.join(arena, &.{ root, "data" });
    const target = try std.fs.path.join(arena, &.{ root, "data/branches/recipes" });
    const keys = [_][]const u8{ "2026/11/cake-ab12.webp", "2026/11/gone-cd34.webp", "../x" };
    const linked = try fill(io, arena, production_data, target, &keys);
    const branch = "data/branches/recipes/data/media/2026/11/";
    const expected = [_][2][]const u8{
        .{ "cake-ab12.webp", "the live picture" },
        .{ "tart-ef56.webp", "another" },
        .{ "pie-0a0b.webp", "the branch's own" },
    };
    var buffer: [64]u8 = undefined;

    try std.testing.expectEqual(@as(u32, 2), linked);

    for (expected) |file| {
        const path = try std.fs.path.join(arena, &.{ branch, file[0] });

        try std.testing.expectEqualStrings(file[1], try scratch.dir.readFile(io, path, &buffer));
    }
}
