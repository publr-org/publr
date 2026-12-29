//! A reload beside `serve`'s loop (`AppsHost.beside`): the folder's apps compiled on a thread
//! of their own while the apps before keep serving, then swapped in on a later turn.
const std = @import("std");
const sdk = @import("../sdk.zig");
const routes = @import("routes.zig");
const apps_host = @import("apps_host.zig");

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
}
