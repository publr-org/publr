//! What an app's earlier build left, cleared without the server waiting for the disk: each
//! entry of `<output>/<app>/` is moved, one rename each, into a folder of its own beside it
//! (`<output>/.cleared-<app>-<n>`), and that folder is deleted on a thread of its own, files
//! only. A folder a stopped server left half deleted is deleted with the next one.
const std = @import("std");
const builtin = @import("builtin");

const prefix = ".cleared-";

/// Moves `names` out of `out` into a new folder beside it under `output_dir`, then deletes
/// it, and any left before, on a thread; false when they could not be moved (nothing moved
/// stays moved halfway: the caller deletes what is still there itself).
pub fn move_aside(
    gpa: std.mem.Allocator,
    io: std.Io,
    output_dir: []const u8,
    app_name: []const u8,
    out: std.Io.Dir,
    names: []const []const u8,
) bool {
    std.debug.assert(output_dir.len > 0);
    std.debug.assert(app_name.len > 0);

    // Dropped error: with no output folder to move into, the caller clears in place.
    var parent = std.Io.Dir.cwd().openDir(io, output_dir, .{}) catch return false;
    defer parent.close(io);

    var name_buffer: [256]u8 = undefined;
    const stamp = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    // Dropped error: a name too long is cleared where it is instead.
    const trash = std.fmt.bufPrint(&name_buffer, "{s}{s}-{d}", .{ prefix, app_name, stamp }) catch
        return false;

    // Dropped error: with no folder to move into, the entries are cleared where they are.
    var folder = parent.createDirPathOpen(io, trash, .{}) catch return false;
    defer folder.close(io);

    for (names) |name| {
        // Dropped error: one that does not move is cleared where it is by the caller.
        std.Io.Dir.rename(out, name, folder, name, io) catch return false;
    }

    start_delete(gpa, io, output_dir);

    return true;
}

/// Every `.cleared-*` folder under `output_dir` deleted on a thread of its own.
fn start_delete(gpa: std.mem.Allocator, io: std.Io, output_dir: []const u8) void {
    std.debug.assert(output_dir.len > 0);

    // Dropped error: said in the log; the next build deletes it.
    const owned = gpa.dupe(u8, output_dir) catch |err| {
        std.log.warn("apps: an earlier build is left to the next one: {t}", .{err});
        return;
    };

    // The browser build has no threads: deleted here.
    if (comptime builtin.single_threaded) {
        return delete_all(gpa, io, owned);
    }

    // Dropped error: said in the log, and deleted here instead.
    const thread = std.Thread.spawn(.{}, delete_all, .{ gpa, io, owned }) catch |err| {
        // No thread to be had: deleted here, the loop waiting, rather than left.
        std.log.info("apps: an earlier build cleared here: {t}", .{err});
        delete_all(gpa, io, owned);
        return;
    };

    thread.detach();
}

fn delete_all(gpa: std.mem.Allocator, io: std.Io, output_dir: []const u8) void {
    std.debug.assert(output_dir.len > 0);

    defer gpa.free(output_dir);

    var parent = std.Io.Dir.cwd().openDir(io, output_dir, .{
        .iterate = true,
        // Dropped error: an output folder that cannot be opened has nothing to delete.
    }) catch return;
    defer parent.close(io);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    var names: std.ArrayList([]const u8) = .empty;
    var entries = parent.iterate();

    // Listed whole first: deleting while the folder is read may skip entries.
    // Dropped error: a folder that cannot be read on is left to the next build.
    while (entries.next(io) catch null) |entry| {
        if (std.mem.startsWith(u8, entry.name, prefix)) {
            // Dropped error: out of memory leaves the rest to the next build.
            const kept = arena_state.allocator().dupe(u8, entry.name) catch return;

            // Dropped error: out of memory leaves the rest to the next build.
            names.append(arena_state.allocator(), kept) catch return;
        }
    }

    for (names.items) |name| {
        // Dropped error: a folder another thread deletes already, or that will not go, is
        // tried again with the next one.
        parent.deleteTree(io, name) catch |err| {
            std.log.info("apps: {s} left to the next build: {t}", .{ name, err });
        };
    }
}

test "an earlier build moves aside at once and is deleted beside" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    try temporary.dir.createDirPath(io, "output/www/posts");
    try temporary.dir.writeFile(io, .{
        .sub_path = "output/www/index.html",
        .data = "old",
    });
    try temporary.dir.writeFile(io, .{
        .sub_path = "output/www/posts/a.html",
        .data = "old",
    });

    const root = try temporary.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const output = try std.fs.path.join(std.testing.allocator, &.{ root, "output" });
    defer std.testing.allocator.free(output);

    var out = try temporary.dir.openDir(io, "output/www", .{});
    defer out.close(io);

    const names = [_][]const u8{ "index.html", "posts" };

    try std.testing.expect(move_aside(std.testing.allocator, io, output, "www", out, &names));
    try std.testing.expectError(error.FileNotFound, out.access(io, "index.html", .{}));

    // Deleted beside: gone within a moment.
    var looks: u32 = 0;
    var left = true;

    while (left and looks < 200) : (looks += 1) {
        try io.sleep(.fromMilliseconds(10), .awake);

        var parent = try temporary.dir.openDir(io, "output", .{
            .iterate = true,
        });
        defer parent.close(io);

        var entries = parent.iterate();

        left = false;

        while (try entries.next(io)) |entry| {
            left = left or std.mem.startsWith(u8, entry.name, prefix);
        }
    }

    try std.testing.expect(!left);
    // Its own memory given back just after.
    try io.sleep(.fromMilliseconds(50), .awake);
}
