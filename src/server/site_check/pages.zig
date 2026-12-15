//! Every page and island of every app drawn once, as `publr build` draws them, then those
//! drawn per visitor as a visitor who is not signed in: each that cannot be named, with its
//! template, the rest going on.

const std = @import("std");
const server = @import("../../server.zig");
const report = @import("../../lib/report.zig");
const sdk = @import("../../sdk.zig");
const apps_adapter = @import("../../adapters/apps.zig");
const apps_interactive = @import("../apps_interactive.zig");
const build = @import("../../adapters/apps/build.zig");
const draw = @import("../../adapters/apps/pages.zig");
const http = @import("../../lib/http.zig");
const context_module = @import("../../adapters/apps/context.zig");
const state = @import("../../adapters/apps/state.zig");
const routes = @import("../routes.zig");
const Problems = @import("opened.zig").Problems;

const App = apps_adapter.App;
const Specs = []const apps_adapter.spec.Spec;

/// Where the copy's pages are written, beside its database.
const output_name = "checked";

/// Answers how many pages and islands were drawn.
pub fn check(
    init: std.process.Init,
    application: *server.Server,
    project: *routes.Project,
    problems: *Problems,
) !u32 {
    std.debug.assert(project.apps.len == 0);
    std.debug.assert(project.on_copy);

    const arena = init.arena.allocator();
    const folder = apps_adapter.folder;
    const dir = folder.resolve_dir(init.io, state.apps_dir_default);
    const data = std.fs.path.dirname(project.db_path) orelse ".";
    var reason: report.Reason = .{};
    var undrawn: state.Undrawn = .{
        .arena = arena,
    };
    const options: state.Options = .{
        .apps_dir = dir,
        .output_dir = try std.fs.path.join(arena, &.{ data, output_name }),
        .diagnostic = &reason,
        .undrawn = &undrawn,
    };

    if (!try apps_interactive.build(init, project.db_path, dir)) {
        try problems.add(.{
            .kind = .app,
            .where = "apps",
            .why = "The apps' interactive components do not build.",
        });
    }

    const slots = try apps_adapter.provider_slots.sources(arena, application.sandboxed());
    var source = folder.project_apps(init.gpa, init.io, dir, &reason, slots) catch |err| {
        return refused(problems, "apps", &reason, err);
    };
    defer source.deinit();

    var drawn: u32 = 0;
    const all = draw_apps(init, application, project, source.specs, options);

    if (all) |count| {
        drawn = count;
    } else |err| {
        // One that does not load keeps them all from loading: each alone says which.
        if (err == error.OutOfMemory) {
            return err;
        }

        drawn = try each_alone(init, application, project, source.specs, problems, options);
    }

    for (undrawn.list.items) |item| {
        try problems.add(.{
            .kind = .page,
            .where = try std.fmt.allocPrint(arena, "{s}:{s}", .{ item.app, item.place }),
            .file = item.template,
            .why = item.why,
            .visit = item.visit,
        });
    }

    problems.more += undrawn.more;

    return drawn;
}

fn each_alone(
    init: std.process.Init,
    application: *server.Server,
    project: *routes.Project,
    specs: Specs,
    problems: *Problems,
    options: state.Options,
) !u32 {
    std.debug.assert(project.apps.len == 0);

    var drawn: u32 = 0;

    for (specs, 0..) |spec, index| {
        const one = specs[index .. index + 1];

        drawn += draw_apps(init, application, project, one, options) catch |err| blk: {
            break :blk try refused(problems, spec.name, options.diagnostic.?, err);
        };
    }

    return drawn;
}

/// An app that does not load, named with what the engine said; none of it drawn.
fn refused(
    problems: *Problems,
    app: []const u8,
    reason: *const report.Reason,
    err: anyerror,
) !u32 {
    std.debug.assert(app.len > 0);

    const said = reason.text();

    try problems.add(.{
        .kind = .app,
        .where = app,
        .why = if (said.len > 0) said else @errorName(err),
    });

    return 0;
}

fn draw_apps(
    init: std.process.Init,
    application: *server.Server,
    project: *routes.Project,
    specs: Specs,
    options: state.Options,
) !u32 {
    std.debug.assert(project.apps.len == 0);

    if (specs.len == 0) {
        return 0;
    }

    const apps = try init.gpa.alloc(App, specs.len);
    defer init.gpa.free(apps);
    const now_ms = sdk.context.wall_clock_ms(init.io);
    const index = &application.index;

    try apps_adapter.load.open(project, specs, apps, init.gpa, index, now_ms, options);
    defer apps_adapter.load.close(project);

    var drawn: u32 = 0;

    for (project.apps) |*app| {
        const summary = try build.build_pages(app, project, .ahead);

        drawn += summary.pages + summary.islands;
        drawn += try per_visitor(app, project);
    }

    return drawn;
}

/// What a visitor who is not signed in sends for `path`: pages drawn per visitor read who is
/// signed in, the cookies and the address from it.
fn visit(arena: std.mem.Allocator, path: []const u8) !*http.Request {
    std.debug.assert(path.len > 0 and path[0] == '/');

    const head = try std.fmt.allocPrint(
        arena,
        "GET {s} HTTP/1.1\r\nHost: localhost\r\n\r\n",
        .{path},
    );
    const wire = try arena.create(std.meta.Child(@FieldType(http.Request, "inner")));
    const request = try arena.create(http.Request);

    wire.* = (try http.parse(head)).complete;
    request.* = .{
        .inner = wire,
        .body = "",
    };

    return request;
}

/// The pages and islands no build draws: each once, for nobody signed in. One that sends its
/// visitor elsewhere, or has nothing to show at that address, is fine.
fn per_visitor(app: *App, project: *const routes.Project) !u32 {
    std.debug.assert(app.css.len > 0);

    const program = app.program orelse return 0;
    var drawn: u32 = 0;

    for (program.routes) |*route| {
        if (!route.live or route.kind != .static) {
            continue;
        }

        var arena_state = std.heap.ArenaAllocator.init(app.gpa);
        defer arena_state.deinit();

        var redirect_to: ?[]const u8 = null;
        const visited: context_module.Context = .{
            .arena = arena_state.allocator(),
            .project = project,
            .app = app,
            .request = try visit(arena_state.allocator(), route.pattern),
            .live = true,
            .route = route,
            .redirect_to = &redirect_to,
        };

        if (draw.render_page(visited.arena, app, route.template, visited)) |_| {
            drawn += 1;
        } else |err| switch (err) {
            error.Redirect, error.EntryNotFound => drawn += 1,
            else => try build.leave_undrawn(app, route.pattern, route.template, err),
        }
    }

    for (program.islands) |*island| {
        if (!island.dynamic) {
            continue;
        }

        var arena_state = std.heap.ArenaAllocator.init(app.gpa);
        defer arena_state.deinit();

        const visited: context_module.Context = .{
            .arena = arena_state.allocator(),
            .project = project,
            .app = app,
            .request = try visit(arena_state.allocator(), "/"),
            .live = true,
        };

        if (draw.render_fragment(visited.arena, app, island, visited)) |_| {
            drawn += 1;
        } else |err| switch (err) {
            error.Redirect, error.EntryNotFound => drawn += 1,
            else => try build.leave_island_undrawn(app, island, err),
        }
    }

    return drawn;
}
