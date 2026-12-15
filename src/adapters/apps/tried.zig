//! The apps' dynamic pages and dynamic islands rendered once when they load, for a visitor
//! nobody knows, before they replace the apps serving: a template that throws where every
//! visitor would see it is refused then, as one that does not compile is. A page built ahead
//! is tried too, once for each template that changed in the load (its full build comes after,
//! in the background). Nothing is written and nothing is recorded; an answer that depends on
//! the data (a record not published, a call refused, a redirect) is the page's own business.
const std = @import("std");
const engine = @import("../../template.zig");
const build = @import("build.zig");
const pages = @import("pages.zig");
const report = @import("../../lib/report.zig");
const sdk = @import("../../sdk.zig");
const App = @import("state.zig").App;
const Context = @import("context.zig").Context;
const Project = @import("../../server/project.zig").Project;

/// False, with why in `reason`, when one of the app's dynamic templates throws.
pub fn dynamic_templates(project: *const Project, app: *const App, reason: *report.Reason) !bool {
    std.debug.assert(app.spec.name.len > 0);
    std.debug.assert(project.connection.transaction_depth == 0);

    const program = app.program orelse return true;

    for (program.routes) |route| {
        if (!route.live) {
            continue;
        }

        if (!try tried(project, app, route.template, null, reason)) {
            return false;
        }
    }

    for (program.islands) |*island| {
        if (!island.dynamic) {
            continue;
        }

        if (!try tried(project, app, island.template, island, reason)) {
            return false;
        }
    }

    return true;
}

/// False, with why in `reason`, when a page built ahead throws: one page of each template
/// that changed since `before` (the app as it was served; every template when there is
/// none), the first route built ahead that draws it, itself or through a layout or a
/// component. A `[slug]` route is drawn for its first record, as its build would; one with
/// no record yet is left to its build. One render per changed template, not per page; a
/// failure that depends on the data is the build's, which writes it to the errors list.
pub fn changed_static_templates(
    project: *const Project,
    app: *const App,
    before: ?*const App,
    reason: *report.Reason,
) !bool {
    std.debug.assert(app.spec.name.len > 0);
    std.debug.assert(project.connection.transaction_depth == 0);

    const program = app.program orelse return true;
    var arena_state = std.heap.ArenaAllocator.init(app.gpa);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const done = try arena.alloc(bool, program.routes.len);
    var rendered: u32 = 0;
    const started_ms = sdk.context.wall_clock_ms(project.io);

    @memset(done, false);

    for (program.templates, 0..) |*template, index| {
        if (!changed(template, before)) {
            continue;
        }

        const found = try static_route_of(arena, program, @intCast(index)) orelse continue;

        if (done[found]) {
            continue;
        }

        done[found] = true;
        rendered += 1;

        if (!try tried_static(project, app, &program.routes[found], reason)) {
            return false;
        }
    }

    if (rendered > 0) {
        report.info("[{s}] {d} changed page template(s) tried at load in {d} ms\n", .{
            app.spec.name,
            rendered,
            sdk.context.wall_clock_ms(project.io) - started_ms,
        });
    }

    return true;
}

/// Whether the app as it was served had no such template, or had it with other source.
fn changed(template: *const engine.Template, before: ?*const App) bool {
    std.debug.assert(template.rel.len > 0);

    const served = before orelse return true;
    const program = served.program orelse return true;

    for (program.templates) |*old| {
        if (std.mem.eql(u8, old.rel, template.rel)) {
            return !std.mem.eql(u8, old.source, template.source);
        }
    }

    return true;
}

/// The first route built ahead whose page draws the template: a page with no params before
/// a `[slug]` one (the routes' own order); none for a catch-all or a page rendered per
/// request.
fn static_route_of(arena: std.mem.Allocator, program: *const engine.Program, index: u32) !?u32 {
    std.debug.assert(index < program.templates.len);

    for (program.routes, 0..) |route, at| {
        if (route.live or route.kind == .catch_all) {
            continue;
        }

        var scratch = std.heap.ArenaAllocator.init(arena);
        defer scratch.deinit();

        if (try engine.impact.draws(scratch.allocator(), program, route.template, index)) {
            return @intCast(at);
        }
    }

    return null;
}

fn tried_static(
    project: *const Project,
    app: *const App,
    route: *const engine.Route,
    reason: *report.Reason,
) !bool {
    std.debug.assert(!route.live);
    std.debug.assert(route.template < app.pages().templates.len);

    var arena_state = std.heap.ArenaAllocator.init(app.gpa);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var context: Context = .{
        .arena = arena,
        .project = project,
        .app = app,
        .route = route,
        .for_nobody = true,
    };
    var url = route.pattern;

    if (route.kind == .dynamic) {
        const shown = try build.slugs_of(app, project, arena, route, .{});

        if (shown.len == 0) {
            return true;
        }

        context.params = .{
            .slug = shown[0].slug,
        };
        url = try engine.substitute(arena, route.pattern, shown[0].slug);
    }

    const rel = app.pages().templates[route.template].rel;

    _ = pages.render_file_page(arena, app, route.template, context) catch |err| {
        if (!thrown(err)) {
            return true;
        }

        const said = if (app.options.diagnostic) |kept| kept.text() else "";

        reason.set("[{s}] `{s}`, tried at load as {s}: {s}", .{
            app.spec.name,
            rel,
            url,
            if (said.len > 0) said else @errorName(err),
        });

        return false;
    };

    return true;
}

fn tried(
    project: *const Project,
    app: *const App,
    index: u32,
    island: ?*const engine.Island,
    reason: *report.Reason,
) !bool {
    std.debug.assert(index < app.pages().templates.len);
    std.debug.assert(reason.len == 0 or reason.len <= reason.buffer.len);

    var arena_state = std.heap.ArenaAllocator.init(app.gpa);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const context: Context = .{
        .arena = arena,
        .project = project,
        .app = app,
        .for_nobody = true,
    };
    const rel = app.pages().templates[index].rel;
    const rendered = if (island) |found|
        pages.render_fragment(arena, app, found, context)
    else
        pages.render_file_page(arena, app, index, context);

    _ = rendered catch |err| {
        if (!thrown(err)) {
            return true;
        }

        // The engine's message, when the render kept one.
        const said = if (app.options.diagnostic) |kept| kept.text() else "";

        reason.set("[{s}] `{s}`, tried for a visitor nobody knows: {s}", .{
            app.spec.name,
            rel,
            if (said.len > 0) said else @errorName(err),
        });

        return false;
    };

    return true;
}

/// An error the template's own code made, the same for every visitor: a JavaScript
/// exception, or a value JSX cannot write.
fn thrown(err: anyerror) bool {
    std.debug.assert(@errorName(err).len > 0);

    const own = [_]anyerror{
        error.JavaScript,
        error.InvalidJavaScriptChild,
        error.InvalidJavaScriptElement,
        error.InvalidJavaScriptAttribute,
        error.InvalidJavaScriptScalar,
        error.InvalidRawHTML,
        error.InvalidEntry,
    };

    for (own) |candidate| {
        if (err == candidate) {
            return true;
        }
    }

    return false;
}

const Harness = @import("../apps.zig").Harness;

test "the fixture apps' dynamic pages and islands render for a visitor nobody knows" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    var reason: report.Reason = .{};

    for (&harness.apps) |*app| {
        try std.testing.expect(try dynamic_templates(&harness.flow.project, app, &reason));
    }

    try std.testing.expectEqual(@as(u32, 0), reason.len);
}

test "a dynamic page that throws is refused; one whose record is not there is not" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    const app = harness.app;
    const kept = app.program;
    defer app.program = kept;

    var diagnostic: engine.Diagnostic = .{
        .arena = harness.arena_state.allocator(),
    };
    const program = try engine.load(std.testing.allocator, &.{
        .{
            .rel = "content/missing/[slug].dynamic.publr",
            .source = "---\nconst note = Publr.request.getEntry({ type: 'post' });\n---\n" ++
                "<p>{note.title}</p>",
        },
        .{
            .rel = "content/boom.dynamic.publr",
            .source = "---\nconst who = Publr.request.session;\n---\n<p>{who.email}</p>",
        },
    }, &diagnostic, kept.?.options);
    defer {
        program.deinit();
        std.testing.allocator.destroy(program);
    }

    app.program = program;

    var reason: report.Reason = .{};

    try std.testing.expect(!try dynamic_templates(&harness.flow.project, app, &reason));
    const said = reason.text();

    try std.testing.expect(std.mem.indexOf(u8, said, "content/boom.dynamic.publr") != null);
    try std.testing.expect(std.mem.indexOf(u8, said, "missing") == null);
}

test "a changed page built ahead that throws is refused; the same one unchanged is not tried" {
    var harness: Harness = undefined;
    try harness.init(.{});
    defer harness.deinit();

    const app = harness.app;
    const kept = app.program;
    defer app.program = kept;

    var diagnostic: engine.Diagnostic = .{
        .arena = harness.arena_state.allocator(),
    };
    const program = try engine.load(std.testing.allocator, &.{
        .{
            .rel = "layouts/base.publr",
            .source = "---\nconst ld = { name: 'x' };\n---\n" ++
                "<head><meta content={ld} /></head><slot />",
        },
        .{
            .rel = "content/fine.publr",
            .source = "<p>fine</p>",
        },
        .{
            .rel = "content/about.publr",
            .source = "---\nimport Base from '../layouts/base.publr';\n---\n" ++
                "<Base><p>about</p></Base>",
        },
    }, &diagnostic, kept.?.options);
    defer {
        program.deinit();
        std.testing.allocator.destroy(program);
    }

    app.program = program;

    var reason: report.Reason = .{};

    const project = &harness.flow.project;

    try std.testing.expect(!try changed_static_templates(project, app, null, &reason));
    try std.testing.expect(std.mem.indexOf(u8, reason.text(), "content/about.publr") != null);

    reason = .{};

    try std.testing.expect(try changed_static_templates(project, app, app, &reason));
    try std.testing.expectEqual(@as(u32, 0), reason.len);
}
