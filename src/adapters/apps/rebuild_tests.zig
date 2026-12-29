//! What `serve` does after a change: the files of the pages it reached are dropped, never
//! rendered again at once; the first visit builds each, and a static export still writes
//! every page.

const std = @import("std");
const sdk = @import("../../sdk.zig");
const deps = @import("../../lib/deps.zig");
const build = @import("build.zig");
const rebuild = @import("rebuild.zig");
const markers = @import("markers.zig");
const fill = @import("fill.zig");
const App = @import("state.zig").App;
const Harness = @import("../apps.zig").Harness;

fn later() i64 {
    const now_ms = sdk.context.wall_clock_ms(std.testing.io);

    std.debug.assert(now_ms > 0);

    return now_ms + deps.quiet_ms + 1;
}

fn contains(text: []const u8, needle: []const u8) bool {
    std.debug.assert(needle.len > 0);

    return std.mem.indexOf(u8, text, needle) != null;
}

/// Whether some static island file of `app` holds `needle`.
fn island_holds(app: *App, arena: std.mem.Allocator, needle: []const u8) bool {
    std.debug.assert(needle.len > 0);

    for (app.pages().islands) |*island| {
        if (island.dynamic) {
            continue;
        }

        const html = build.built_island(app, arena, island.key) orelse continue;

        if (contains(html, needle)) {
            return true;
        }
    }

    return false;
}

test "on_visit: a change drops the pages it reached; their first visit builds them fresh" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();

    harness.app.output = scratch.dir;
    defer harness.app.output = null;

    const project = &harness.flow.project;
    const arena = harness.arena_state.allocator();
    const app = harness.app;

    _ = try harness.publish("First");
    _ = try build.build(app, project);
    // The first publish is in the build already.
    try build.drain(project);
    try std.testing.expect(build.built_page(app, arena, "/posts") != null);
    try std.testing.expect(build.built_page(app, arena, "/") != null);
    try std.testing.expect(!markers.dropped(app));

    _ = try harness.publish("Second");
    rebuild.flush(project, later());

    // Nothing rendered again: the listing and the home page are gone, the new post's page
    // was never written, and a post the change did not reach keeps its file.
    try std.testing.expect(build.built_page(app, arena, "/posts") == null);
    try std.testing.expect(build.built_page(app, arena, "/") == null);
    try std.testing.expect(build.built_page(app, arena, "/posts/second") == null);
    try std.testing.expect(build.built_page(app, arena, "/posts/first") != null);
    // A static island is rendered again at once, as before.
    try std.testing.expect(island_holds(app, arena, "Second"));

    // The first visit renders it now, with the change, and writes its file.
    const first = try harness.get("/posts");
    try std.testing.expectEqualStrings("on-visit", first.header("X-Publr-Built").?);
    try std.testing.expect(contains(first.body, "Second"));

    const written = build.built_page(app, arena, "/posts").?;
    try std.testing.expect(contains(written, "Second"));

    const again = try harness.get("/posts");
    try std.testing.expectEqualStrings("file", again.header("X-Publr-Served").?);
    try std.testing.expect(again.header("X-Publr-Built") == null);

    // A page nobody opened keeps no file.
    try std.testing.expect(build.built_page(app, arena, "/") == null);
}

test "on_visit: serve leaves dropped pages be; a static export writes every one" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();

    harness.app.output = scratch.dir;
    defer harness.app.output = null;

    const project = &harness.flow.project;
    const arena = harness.arena_state.allocator();
    const app = harness.app;

    _ = try harness.publish("First");
    _ = try rebuild.refresh(project, .every_page);
    _ = try harness.publish("Second");
    rebuild.flush(project, later());
    try std.testing.expect(markers.dropped(app));

    // `serve` starting again: the folder is current for serving, nothing is built.
    const served = try rebuild.refresh(project, .as_served);
    try std.testing.expectEqual(rebuild.Outcome.current, served.outcome);
    try std.testing.expect(build.built_page(app, arena, "/") == null);

    // `publr build`: every page written, the mark gone.
    const exported = try rebuild.refresh(project, .every_page);
    try std.testing.expectEqual(rebuild.Outcome.built, exported.outcome);
    try std.testing.expect(!markers.dropped(app));

    const home = build.built_page(app, arena, "/").?;
    try std.testing.expect(contains(home, "Second"));
    try std.testing.expect(build.built_page(app, arena, "/posts/second") != null);
}

test "on_visit: an .isr page is built on its first visit and dropped by a change, as before" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();

    harness.app.output = scratch.dir;
    defer harness.app.output = null;

    const project = &harness.flow.project;
    const arena = harness.arena_state.allocator();
    const app = harness.app;

    _ = try harness.publish("First");
    _ = try build.build(app, project);
    // The first publish is in the build already.
    try build.drain(project);

    // Not built with the site.
    try std.testing.expect(build.built_page(app, arena, "/latest") == null);

    const first = try harness.get("/latest");
    try std.testing.expectEqualStrings("on-visit", first.header("X-Publr-Built").?);
    try std.testing.expect(contains(build.built_page(app, arena, "/latest").?, "First"));

    _ = try harness.publish("Second");
    rebuild.flush(project, later());
    try std.testing.expect(build.built_page(app, arena, "/latest") == null);

    const again = try harness.get("/latest");
    try std.testing.expectEqualStrings("on-visit", again.header("X-Publr-Built").?);
    try std.testing.expect(contains(again.body, "Second"));
}

test "on_visit: a change too wide to plan drops every page and drains the queue" {
    var harness: Harness = undefined;
    try harness.init(.{
        .edge_max_age = 86_400,
    });
    defer harness.deinit();

    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();

    harness.app.output = scratch.dir;
    defer harness.app.output = null;

    const project = &harness.flow.project;
    const arena = harness.arena_state.allocator();
    const app = harness.app;

    _ = try harness.publish("First");
    _ = try build.build(app, project);
    // The first publish is in the build already.
    try build.drain(project);

    const revision = try app.index.published_revision();

    // One artifact is the most a batch may reach: the next publish reaches more.
    harness.index.options.fanout_max = 1;
    _ = try harness.publish("Second");
    rebuild.flush(project, later());

    try std.testing.expect(!rebuild.due(project, later()));
    try std.testing.expect(build.built_page(app, arena, "/posts/first") == null);
    try std.testing.expect(build.built_page(app, arena, "/") == null);
    try std.testing.expect(build.built_404(app, arena) != null);
    try std.testing.expect(markers.current(app));
    try std.testing.expect(markers.dropped(app));

    // A CDN in front purges the whole app.
    const published = try app.index.published_since(arena, revision);
    var whole = false;

    for (published.names) |name| {
        whole = whole or std.mem.eql(u8, name, app.spec.name);
    }

    try std.testing.expect(whole);

    const home = try harness.get("/");
    try std.testing.expectEqualStrings("on-visit", home.header("X-Publr-Built").?);
    try std.testing.expect(contains(home.body, "Second"));
}

test "on_visit: a change a CDN must follow: every dropped page is published for purging" {
    var harness: Harness = undefined;
    try harness.init(.{
        .edge_max_age = 86_400,
    });
    defer harness.deinit();

    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();

    harness.app.output = scratch.dir;
    defer harness.app.output = null;

    const project = &harness.flow.project;
    const arena = harness.arena_state.allocator();
    const app = harness.app;

    _ = try harness.publish("First");
    _ = try build.build(app, project);
    // The first publish is in the build already.
    try build.drain(project);

    const revision = try app.index.published_revision();

    _ = try harness.publish("Second");
    rebuild.flush(project, later());

    const published = try app.index.published_since(arena, revision);
    const listing = try std.fmt.allocPrint(arena, "{s}:/posts", .{app.spec.name});
    const home = try std.fmt.allocPrint(arena, "{s}:/", .{app.spec.name});
    const new_page = try std.fmt.allocPrint(arena, "{s}:/posts/second", .{app.spec.name});
    var found: u32 = 0;

    for (published.names) |name| {
        for ([_][]const u8{ listing, home, new_page }) |wanted| {
            if (std.mem.eql(u8, name, wanted)) {
                found += 1;
            }
        }
    }

    try std.testing.expect(!published.reset);
    try std.testing.expectEqual(@as(u32, 3), found);
}

/// What a pass saw of the definitions cache before each page.
const Seen = struct {
    cache: *sdk.DefinitionCache,
    begun: u32 = 0,
    asked: u32 = 0,

    fn asked_before(context: *anyopaque) ?[]const u8 {
        const seen: *Seen = @ptrCast(@alignCast(context));

        std.debug.assert(seen.begun <= seen.asked);

        seen.asked += 1;
        seen.begun += @intFromBool(seen.cache.arena != null);

        return null;
    }
};

test "pages pass: its pages read the definitions as one call, ended once it is done" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();

    harness.app.output = scratch.dir;
    defer harness.app.output = null;

    var cache: sdk.DefinitionCache = .{};

    cache.keep(std.testing.allocator);
    defer cache.deinit();
    cache.lasting.db = &harness.inner.fixture.connection;

    const project = &harness.flow.project;

    _ = try harness.publish("First");
    _ = try rebuild.refresh(project, .every_page);
    _ = try harness.publish("Second");
    rebuild.flush(project, later());

    project.definitions = &cache;
    defer project.definitions = null;

    var seen: Seen = .{
        .cache = &cache,
    };
    const done = try fill.pass(project, std.testing.allocator, .{
        .context = &seen,
        .asked = Seen.asked_before,
    });

    // Every page drawn inside the call, and the call over once the pass is.
    try std.testing.expect(done.written > 0);
    try std.testing.expect(seen.asked > 0);
    try std.testing.expectEqual(seen.asked, seen.begun);
    try std.testing.expect(cache.arena == null);
}
