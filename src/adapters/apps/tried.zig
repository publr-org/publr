//! The apps' dynamic pages and dynamic islands rendered once when they load, for a visitor
//! nobody knows, before they replace the apps serving: a template that throws where every
//! visitor would see it is refused then, as one that does not compile is. A static page is
//! tried by its build. Nothing is written and nothing is recorded; an answer that depends on
//! the data (a record not published, a call refused, a redirect) is the page's own business.
const std = @import("std");
const engine = @import("../../template.zig");
const pages = @import("pages.zig");
const report = @import("../../lib/report.zig");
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
