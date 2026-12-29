//! A reload beside `serve`'s loop (`AppsHost.beside`): the folder's apps compiled on a thread
//! of their own while the apps before keep serving, then swapped in on a later turn.
const std = @import("std");
const sdk = @import("../sdk.zig");
const routes = @import("routes.zig");
const apps_host = @import("apps_host.zig");
const Watch = @import("apps_watch.zig").Watch;

test "a reload beside the loop compiles aside, the apps before serving, then swaps them in" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    var index = try @import("../lib/deps.zig").Index.open(&harness.fixture.connection, .{});
    var project: routes.Project = .{
        .connection = &harness.fixture.connection,
        .auth = &harness.auth,
        .io = std.testing.io,
    };
    var output = std.testing.tmpDir(.{});
    defer output.cleanup();
    const path = try output.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var host: apps_host.AppsHost = .{
        .gpa = std.testing.allocator,
        .index = &index,
        .project = &project,
        .mode = .{
            .options = .{
                .output_dir = path,
                .apps_dir = "fixtures/apps",
            },
            .serves = false,
        },
    };
    defer host.close();

    try host.reload();

    const before = project.apps.ptr;

    try std.testing.expect(project.apps.len > 0);

    host.beside = true;

    try std.testing.expectError(error.BeingMade, host.reload());
    // Asked again while it compiles: still on its way, the apps before still served.
    try std.testing.expectError(error.BeingMade, host.reload());
    try std.testing.expectEqual(before, project.apps.ptr);

    var turns: u32 = 0;

    while (host.preparing != null and turns < 3000) : (turns += 1) {
        host.tick();
        try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
    }

    try std.testing.expect(host.preparing == null);
    try std.testing.expect(project.apps.ptr != before);
    try std.testing.expectEqual(host.apps.len, project.apps.len);

    for (project.apps) |*app| {
        try std.testing.expect(app.options.diagnostic == &host.reason);
    }

    // Nobody waited for that one: whoever asks now gets a load of their own, and its end.
    const loaded = project.apps.ptr;

    try std.testing.expectError(error.BeingMade, host.load());
    try std.testing.expectError(error.BeingMade, host.load());
    try turned(&host);
    try host.load();
    try std.testing.expect(project.apps.ptr != loaded);
    try std.testing.expect(host.preparing == null);

    // Told once: asked anew, it loads anew.
    try std.testing.expectError(error.BeingMade, host.load());
    try turned(&host);

    // Whoever asked is gone: their answer is not the next one's.
    host.asked.loaded = .fromNanoseconds(0);
    try std.testing.expectError(error.BeingMade, host.load());
    try turned(&host);
    try host.load();
}

test "a load asked for that is refused says so to whoever asked, the apps before serving" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    var index = try @import("../lib/deps.zig").Index.open(&harness.fixture.connection, .{});
    var project: routes.Project = .{
        .connection = &harness.fixture.connection,
        .auth = &harness.auth,
        .io = std.testing.io,
    };
    var site = std.testing.tmpDir(.{});
    defer site.cleanup();
    const io = std.testing.io;
    const path = try site.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const apps_dir = try std.fs.path.join(std.testing.allocator, &.{ path, "apps" });
    defer std.testing.allocator.free(apps_dir);

    try site.dir.createDirPath(io, "apps/site/content");
    try site.dir.writeFile(io, .{
        .sub_path = "apps/site/app.zon",
        .data = ".{ .name = \"site\", .mount = .{ .path = \"/\" } }\n",
    });
    try site.dir.writeFile(io, .{
        .sub_path = "apps/site/content/index.publr",
        .data = "<html><body>Hi</body></html>\n",
    });

    var host: apps_host.AppsHost = .{
        .gpa = std.testing.allocator,
        .index = &index,
        .project = &project,
        .mode = .{
            .options = .{
                .output_dir = path,
                .apps_dir = apps_dir,
            },
            .serves = false,
        },
    };
    defer host.close();

    try host.reload();
    host.beside = true;

    const before = project.apps.ptr;

    try site.dir.writeFile(io, .{
        .sub_path = "apps/site/content/index.publr",
        .data = "<html><body>{</body></html>\n",
    });
    try std.testing.expectError(error.BeingMade, host.load());
    try turned(&host);

    if (host.load()) |_| {
        return error.TestExpectedRefusal;
    } else |err| {
        try std.testing.expect(err != error.BeingMade);
    }

    try std.testing.expect(host.reason.len > 0);
    try std.testing.expectEqual(before, project.apps.ptr);
}

test "apps broken when the server started are served once corrected, seen or loaded" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    var index = try @import("../lib/deps.zig").Index.open(&harness.fixture.connection, .{});
    var project: routes.Project = .{
        .connection = &harness.fixture.connection,
        .auth = &harness.auth,
        .io = std.testing.io,
    };
    var site = std.testing.tmpDir(.{});
    defer site.cleanup();
    const io = std.testing.io;
    const path = try site.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const apps_dir = try std.fs.path.join(std.testing.allocator, &.{ path, "apps" });
    defer std.testing.allocator.free(apps_dir);

    try site.dir.createDirPath(io, "apps/site/content");
    try site.dir.writeFile(io, .{
        .sub_path = "apps/site/app.zon",
        .data = ".{ .name = \"site\", .mount = .{ .path = \"/\" } }\n",
    });
    try site.dir.writeFile(io, .{
        .sub_path = "apps/site/content/index.publr",
        .data = "<html><body>{</body></html>\n",
    });

    var host: apps_host.AppsHost = .{
        .gpa = std.testing.allocator,
        .index = &index,
        .project = &project,
        .mode = .{
            .options = .{
                .output_dir = path,
                .apps_dir = apps_dir,
            },
            .serves = false,
        },
    };
    defer host.close();

    host.start();
    try std.testing.expect(project.apps_failed);
    host.beside = true;

    // Nothing changed since: the watch leaves the folder alone.
    var watch: Watch = .{};

    watch.tick(&host);
    watch.tick(&host);
    try std.testing.expect(host.preparing == null);

    // Still broken: the load is refused and the site stays down.
    try std.testing.expectError(error.BeingMade, host.load());
    try turned(&host);
    try std.testing.expectError(error.AppsRefused, host.load());
    try std.testing.expect(project.apps_failed);

    try site.dir.writeFile(io, .{
        .sub_path = "apps/site/content/index.publr",
        .data = "<html><body>Hi</body></html>\n",
    });
    // Seen by the watch once the folder holds still, with no load asked for.
    watch.tick(&host);
    watch.tick(&host);
    try turned(&host);
    try std.testing.expect(!project.apps_failed);
    try std.testing.expectEqual(@as(usize, 1), project.apps.len);

    // Down for any reason, a load asked for brings it back as well.
    project.apps_failed = true;
    try std.testing.expectError(error.BeingMade, host.load());
    try turned(&host);
    try host.load();
    try std.testing.expect(!project.apps_failed);
}

/// The loop's turns until nothing is compiled beside it.
fn turned(host: *apps_host.AppsHost) !void {
    std.debug.assert(host.beside);

    var turns: u32 = 0;

    while (host.preparing != null and turns < 3000) : (turns += 1) {
        host.tick();
        try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
    }

    try std.testing.expect(host.preparing == null);
}
