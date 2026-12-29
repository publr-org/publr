//! `publr apps load`: the project's apps read from its folder again and swapped into the
//! running server, so a changed template is live when the command returns. With no server
//! running, they are checked here, as `serve` would load them.
const std = @import("std");
const http = @import("../lib/http.zig");
const report = @import("../lib/report.zig");
const apps_adapter = @import("../adapters/apps.zig");
const asked_again = @import("asked_again.zig");
const operator = @import("operator.zig");
const sdk = @import("../sdk.zig");
const Project = @import("project.zig").Project;

const SandboxedPlugins = sdk.sandboxed_plugins.SandboxedPlugins;

pub const route = "/_publr/apps/load";

const Answer = struct {
    loaded: u32 = 0,
    dir: []const u8 = "",
    @"error": ?[]const u8 = null,
    /// What the apps do that loads but is likely not meant: for the author to change or mark.
    warnings: []const []const u8 = &.{},
};

pub fn run(init: std.process.Init, db_path: [:0]const u8, args: []const []const u8) !u8 {
    std.debug.assert(db_path.len > 0);

    const named = parse(args) orelse {
        report.err("usage: publr apps load [--apps <dir>]", .{});
        return 2;
    };
    const arena = init.arena.allocator();
    // The apps' interactive components built before the apps load, here: the server links no
    // compiler.
    const built_in = apps_adapter.folder.resolve_dir(init.io, if (named.len > 0)
        named
    else
        apps_adapter.spec.public_dir);

    if (!try @import("apps_interactive.zig").build(init, db_path, built_in)) {
        return 1;
    }

    if (try operator.find(init.io, arena, db_path)) |session| {
        if (named.len > 0) {
            report.err("publr apps load: the running server loads the folder it was started " ++
                "with (`serve --apps`); --apps only checks a folder while no server runs", .{});
            return 2;
        }

        const body = try operator.post_waiting(init.io, arena, session, route, "{}");
        // JSON at the edge: the running server's answer to this command, over HTTP.
        const answer = try std.json.parseFromSliceLeaky(Answer, arena, body, .{});

        return print(init, answer, "the running server");
    }

    const dir = apps_adapter.folder.resolve_dir(init.io, if (named.len > 0)
        named
    else
        apps_adapter.spec.public_dir);
    // The installed plugins' components, as `serve` reads them: an app imports them too.
    const application = try init.gpa.create(@import("../server.zig").Server);
    defer init.gpa.destroy(application);

    try application.init(init, db_path);
    defer application.deinit();

    return print(init, try check_here(init, dir, application.sandboxed()), "");
}

/// The folder `--apps` names, empty when none is named; null for anything else.
fn parse(args: []const []const u8) ?[]const u8 {
    std.debug.assert(args.len < 1 << 16);

    if (args.len == 0) {
        return "";
    }

    if (args.len == 2 and std.mem.eql(u8, args[0], "--apps") and args[1].len > 0) {
        return args[1];
    }

    return null;
}

/// The `apps` operations with no server running: the project's own folder, and `load` only
/// checks it, as `serve` would load it; nothing is swapped.
pub const Checker = struct {
    init: std.process.Init,
    dir: []const u8 = "",
    /// The installed plugins, whose components the apps import as `serve` reads them.
    sandboxed: ?*const SandboxedPlugins = null,
    /// What the last check warned of.
    warned: []const []const u8 = &.{},

    pub fn folder(checker: *Checker) @import("../sdk/context.zig").AppsFolder {
        const named = apps_adapter.spec.public_dir;

        checker.dir = apps_adapter.folder.resolve_dir(checker.init.io, named);

        std.debug.assert(checker.dir.len > 0);

        return .{
            .context = checker,
            .dir = checker.dir,
            .reload = &check,
            .warnings = &warnings,
        };
    }

    fn warnings(context: *anyopaque, arena: std.mem.Allocator) anyerror![]const []const u8 {
        const checker: *Checker = @ptrCast(@alignCast(context));

        std.debug.assert(checker.dir.len > 0);

        return arena.dupe([]const u8, checker.warned);
    }

    fn check(context: *anyopaque) ?[]const u8 {
        const checker: *Checker = @ptrCast(@alignCast(context));

        std.debug.assert(checker.dir.len > 0);

        const answer = check_here(checker.init, checker.dir, checker.sandboxed) catch |err| {
            return @errorName(err);
        };

        checker.warned = answer.warnings;

        return answer.@"error";
    }
};

/// With no server: the apps read and compiled as `serve` would, the installed plugins'
/// components and providers included, nothing swapped.
fn check_here(
    init: std.process.Init,
    dir: []const u8,
    sandboxed: ?*const SandboxedPlugins,
) !Answer {
    std.debug.assert(dir.len > 0);

    const arena = init.arena.allocator();
    var reason: report.Reason = .{};
    const folder = apps_adapter.folder;
    const slots = try apps_adapter.provider_slots.sources(arena, sandboxed);
    var source = folder.project_apps(init.gpa, init.io, dir, &reason, slots) catch |err| {
        const why = if (reason.len > 0) reason.text() else @errorName(err);

        return .{
            .@"error" = try arena.dupe(u8, why),
        };
    };
    defer source.deinit();

    var warnings: std.ArrayList([]const u8) = .empty;

    if (try apps_adapter.check_specs(init.gpa, arena, source.specs, &warnings)) |problem| {
        return .{
            .@"error" = problem,
        };
    }

    return .{
        .loaded = @intCast(source.specs.len),
        .dir = dir,
        .warnings = warnings.items,
    };
}

fn print(init: std.process.Init, answer: Answer, where: []const u8) !u8 {
    std.debug.assert(answer.loaded <= apps_adapter.spec.apps_max);

    if (answer.@"error") |problem| {
        report.err("publr apps load: {s}", .{problem});
        return 1;
    }

    const line = if (where.len > 0)
        try std.fmt.allocPrint(init.arena.allocator(), "{d} apps loaded in {s}, from {s}\n", .{
            answer.loaded,
            where,
            answer.dir,
        })
    else
        try std.fmt.allocPrint(init.arena.allocator(), "{d} apps load from {s}; no server " ++
            "runs, so nothing was swapped\n", .{ answer.loaded, answer.dir });

    try std.Io.File.stdout().writeStreamingAll(init.io, line);

    // Loaded, but likely not meant: the author changes it, or says on the line that it is.
    for (answer.warnings) |warning| {
        const said = try std.fmt.allocPrint(init.arena.allocator(), "warning: {s}\n", .{warning});

        try std.Io.File.stdout().writeStreamingAll(init.io, said);
    }

    return 0;
}

/// `POST /_publr/apps/load`, from the CLI next to this server: the apps read and swapped in.
pub fn handle(
    request: *http.Request,
    response: *http.Response,
    ctx: *http.Context,
) http.Error!void {
    const project = Project.of(ctx);

    if (!operator.authorized(request, project)) {
        return response.text(.forbidden, "Forbidden");
    }

    const host = project.apps_host orelse return response.text(.not_found, "Not Found");

    std.debug.assert(host.project == project);

    host.load() catch |err| {
        // Compiled beside the loop: the request waits, and is answered with how it ended.
        if (err == error.BeingMade) {
            if (try asked_again.again(ctx)) {
                return;
            }

            return response.json(.ok, Answer{
                .@"error" = "the apps are still being compiled: ask again in a moment",
            });
        }

        const why = if (host.reason.len > 0) host.reason.text() else @errorName(err);

        return response.json(.ok, Answer{
            .@"error" = why,
        });
    };

    // Loaded but not built: its pages answer 503, so the load is no success.
    if (host.unbuilt()) |why| {
        return response.json(.ok, Answer{
            .@"error" = why,
        });
    }

    try response.json(.ok, Answer{
        .loaded = @intCast(host.apps.len),
        .dir = host.dir,
        .warnings = try apps_adapter.loaded_warnings(response.arena, host.apps),
    });
}
