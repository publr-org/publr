//! The manifests of the plugins a site runs, read from its database without opening the site:
//! nothing is backed up, migrated or loaded. What `publr find` needs of them.
const std = @import("std");
const db = @import("../../lib/db.zig");
const json = @import("../../lib/json.zig");
const sandboxed_plugin = @import("../../model.zig").sandboxed_plugin;
const site_fits = @import("../site_fits.zig");

const Manifest = sandboxed_plugin.Manifest;

/// Each enabled plugin's, by name; none for a database that never had a plugin.
pub fn of(arena: std.mem.Allocator, db_path: [:0]const u8) ![]const Manifest {
    std.debug.assert(db_path.len > 0);

    const rows = try site_fits.plugin_rows(arena, db_path);
    var manifests: std.ArrayList(Manifest) = .empty;

    for (rows) |row| {
        if (!row.enabled) {
            continue;
        }

        // JSON at the edge: an installed plugin's manifest as its row stores it.
        const manifest = json.parse(Manifest, arena, row.manifest, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            // Dropped error: said; the site leaves out a plugin that does not read, too.
            else => {
                std.log.warn("plugin {s}: its manifest does not read: {t}", .{ row.name, err });
                continue;
            },
        };

        try manifests.append(arena, manifest);
    }

    std.debug.assert(manifests.items.len <= rows.len);

    return manifests.items;
}

test "a site's manifests are read and the site is left as it was" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const io = std.testing.io;
    var scratch = std.testing.tmpDir(.{
        .iterate = true,
    });
    defer scratch.cleanup();

    const root = try scratch.dir.realPathFileAlloc(io, ".", arena);
    const db_path = try std.fs.path.joinZ(arena, &.{ root, "publr.db" });

    // An empty file, as a program that only looked for a database leaves it.
    try scratch.dir.writeFile(io, .{
        .sub_path = "publr.db",
        .data = "",
    });
    try std.testing.expectEqual(@as(usize, 0), (try of(arena, db_path)).len);
    try std.testing.expectEqual(@as(u64, 0), (try scratch.dir.statFile(io, "publr.db", .{})).size);

    {
        var runtime = try db.Runtime.init(.{});
        defer runtime.deinit();
        var connection = try db.open(&runtime, db_path);
        defer connection.close();

        try connection.exec("CREATE TABLE sandboxed_plugins " ++
            "(name TEXT, hash TEXT, manifest TEXT, enabled INTEGER)");
        try connection.exec(
            \\INSERT INTO sandboxed_plugins VALUES
            \\('off', 'a', '{"name":"off","version":"1.0.0","summary":"Off"}', 0),
            \\('shelf', 'b', '{"name":"shelf","version":"1.0.0","summary":"Shelves","operations":
            \\[{"name":"shelf.stock","kind":"read","description":"Counts a shelf"}]}', 1),
            \\('torn', 'c', '{"name":', 1)
        );
    }

    const before = try scratch.dir.readFileAlloc(io, "publr.db", arena, .limited(1 << 20));
    const log_level = std.testing.log_level;

    // The plugin whose manifest does not read is said on purpose.
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;

    const found = try of(arena, db_path);

    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("shelf.stock", found[0].operations[0].name);

    const after = try scratch.dir.readFileAlloc(io, "publr.db", arena, .limited(1 << 20));

    try std.testing.expectEqualSlices(u8, before, after);

    var iterator = scratch.dir.iterate();
    var files: u32 = 0;

    while (try iterator.next(io)) |_| {
        files += 1;
    }

    try std.testing.expectEqual(@as(u32, 1), files);
}
