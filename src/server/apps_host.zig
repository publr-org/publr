//! The apps `serve` holds: read from the project's folder (or, with none there, the
//! binary's own), loaded, and loaded again when `publr apps load` asks, without a restart.
//! An app that does not load affects the apps, never the CMS or its repair tools.
const std = @import("std");
const report = @import("../lib/report.zig");
const routes = @import("routes.zig");
const apps_adapter = @import("../adapters/apps.zig");
const sdk = @import("../sdk.zig");
const build_command = @import("build.zig");
const db = @import("../lib/db.zig");
const Index = @import("../lib/deps.zig").Index;
const identity = @import("../adapters/rest/identity.zig");
const registry = @import("registry.zig");
const apps_watch = @import("apps_watch.zig");
const apps_interactive = @import("apps_interactive.zig");
const apps_lowering = @import("apps_lowering.zig");
const apps_prepare = @import("apps_prepare.zig");
const model_app = @import("../model/app.zig");
const addresses = model_app.addresses;
const outside = @import("../model/outside.zig");
const site_moves = @import("site_moves.zig");

/// How the apps are served: their options (`on_demand` under `--dev`).
pub const Mode = struct {
    options: apps_adapter.Options,
    /// Whether loading brings the builds up to date and announces the apps: `serve` does;
    /// the builder beside it (`pages_run.zig`) only draws pages with them.
    serves: bool = true,
};

/// The load someone asked for and waits on (`AppsHost.load`): on its way, or how it ended,
/// kept until they are told.
const Asked = union(enum) {
    none,
    waiting,
    loaded: std.Io.Timestamp,
    refused: Refused,

    const Refused = struct {
        failure: anyerror,
        at: std.Io.Timestamp,
    };
};

/// How long an ended load's answer waits for whoever asked, who asks several times a second
/// (`asked_again.zig`): older, they are gone, and the next to ask gets a load of their own.
const answer_kept_ms: i64 = 5_000;

pub const AppsHost = struct {
    gpa: std.mem.Allocator,
    index: *Index,
    project: *routes.Project,
    mode: Mode,
    source: ?apps_adapter.folder.Apps = null,
    apps: []apps_adapter.App = &.{},
    reason: report.Reason = .{},
    /// What a load answers when an app did not build: which one, then `reason`.
    failure: report.Reason = .{},
    /// Whether `serve`'s loop looks at this host (`tick`): components are then built beside it.
    beside: bool = false,
    /// The components being built beside the loop (`apps_lowering.zig`).
    lowering: apps_lowering.Lowering = .{},
    /// The folder'"'"'s apps compiled beside the loop (`apps_prepare.zig`), while they are.
    preparing: ?*apps_prepare.Preparing = null,
    asked: Asked = .none,
    /// The folder the apps were last read from.
    dir: []const u8 = "",
    /// That folder as it was when they were read (`apps_watch`): 0 for none.
    stamp: u64 = 0,
    /// The site's own address as `addresses.zon` gave it at the last load, which the apps and
    /// `project.site_origin` point into; unused while the site stays at its `--url`.
    base_buffer: [addresses.url_len_max]u8 = undefined,
    base_len: u32 = 0,
    /// The hosts `project.outside` counts as the server's own, after a move.
    own_hosts: [outside.origins_max][]const u8 = undefined,
    /// What else follows a move while the server runs; none before it is set up.
    follower: ?site_moves.Follower = null,

    /// At startup: a failure is a warning, the admin stays up.
    pub fn start(host: *AppsHost) void {
        // From here on what a reload builds is built beside `serve`'s loop, which ticks it.
        host.beside = apps_lowering.supported and host.mode.serves;

        std.debug.assert(host.project.apps.len == 0);

        host.open() catch |err| {
            host.project.apps_failed = true;
            report.warn_reason(
                host.reason.text(),
                "publr serve: the apps are unavailable: {s}; the admin stays up at /admin",
                .{@errorName(err)},
            );
        };
    }

    /// The apps read from the folder again and swapped in. A folder whose apps do not
    /// compile is refused first, the apps loaded before still serving: why, in `reason`.
    /// Any other failure leaves the apps unavailable until a load succeeds. Where the loop
    /// looks (`beside`), components that changed are built by processes it never waits for:
    /// `error.BeingMade` meanwhile, the apps before serving, and `tick` goes on with the load.
    pub fn reload(host: *AppsHost) !void {
        std.debug.assert(host.project.connection.transaction_depth == 0);

        // Before anything is let go: the apps could not be built again now.
        try db.writable(host.project.connection);

        // Being compiled beside the loop already: swapped in once done (`tick`).
        if (host.preparing != null) {
            return error.BeingMade;
        }

        if (!host.beside) {
            try host.build_interactive();
            return host.swap();
        }

        const db_path = host.project.db_path;

        if (db_path.len > 0) {
            const io = host.project.io;
            const dir = apps_adapter.folder.resolve_dir(io, host.mode.options.apps_dir);

            const stamp = apps_watch.stamp_of(io, dir) orelse 0;

            // Not built, and nothing changed since: the same answer, until something does.
            if (host.lowering.failed_len > 0 and host.lowering.failed_stamp == stamp) {
                host.reason.set("[{s}] its interactive components did not build", .{
                    host.lowering.failed(),
                });
                return error.AppsRefused;
            }

            switch (try host.lowering.begin(host.gpa, io, db_path, dir)) {
                .lowering => return error.BeingMade,
                .ready, .idle => {},
                .failed => unreachable,
            }
        }

        return host.swap();
    }

    /// `reload` for someone waiting for its end (`publr apps load`), who asks again until it
    /// has one: `error.BeingMade` until then, and then how it ended, told once.
    pub fn load(host: *AppsHost) !void {
        std.debug.assert(host.project.connection.transaction_depth == 0);

        const busy = host.preparing != null or host.lowering.busy();

        if (busy) {
            return error.BeingMade;
        }

        const asked = host.asked;

        host.asked = .none;

        switch (asked) {
            .none, .waiting => {},
            .loaded => |at| if (host.told_in_time(at) and host.folder_as_loaded()) {
                return;
            },
            .refused => |refused| if (host.told_in_time(refused.at)) {
                return refused.failure;
            },
        }

        // Begun after it was asked for, so it reads the folder as it is now: one already
        // running then may have read it before the change it was asked for.
        host.reload() catch |err| {
            if (err == error.BeingMade) {
                host.asked = .waiting;
            }

            return err;
        };
    }

    fn told_in_time(host: *const AppsHost, at: std.Io.Timestamp) bool {
        std.debug.assert(answer_kept_ms > 0);

        const now = std.Io.Timestamp.now(host.project.io, .awake);

        return at.durationTo(now).toMilliseconds() < answer_kept_ms;
    }

    /// Whether the folder is still what the apps served now were read from.
    fn folder_as_loaded(host: *const AppsHost) bool {
        std.debug.assert(host.mode.options.apps_dir.len > 0);

        return host.stamp == apps_watch.stamp_of(host.project.io, host.dir) orelse 0;
    }

    /// The load beside the loop ended: how, kept for whoever asked for it.
    fn ended(host: *AppsHost, failure: ?anyerror) void {
        std.debug.assert(host.beside);

        if (host.asked != .waiting) {
            return;
        }

        const now = std.Io.Timestamp.now(host.project.io, .awake);

        host.asked = if (failure) |err| .{
            .refused = .{
                .failure = err,
                .at = now,
            },
        } else .{
            .loaded = now,
        };
    }

    /// The load's rest, once the components are built: the folder's apps compiled, beside
    /// the loop on a thread of their own (`apps_prepare.zig`, `error.BeingMade` until `tick`
    /// finds them done), else here; then their dynamic pages tried and the apps swapped in.
    fn swap(host: *AppsHost) !void {
        std.debug.assert(!host.lowering.busy());
        std.debug.assert(host.preparing == null);

        var arena_state = std.heap.ArenaAllocator.init(host.gpa);
        defer arena_state.deinit();

        var kept: [addresses.entries_max]addresses.Entry = undefined;
        const inputs = host.inputs_of(arena_state.allocator(), &kept) catch |err| {
            host.refused_now();
            return err;
        };

        if (host.beside) {
            host.preparing = try apps_prepare.Preparing.start(inputs);
            return error.BeingMade;
        }

        var prepared = apps_prepare.prepare(inputs, &host.reason) catch |err| {
            host.refused_now();
            return err;
        };

        try host.go_live(&prepared, inputs.options.addresses);
    }

    /// What a load compiles with: the folder, the slots, the options with the addresses
    /// `addresses.zon` gives (in `arena`, `kept`) and the site's address they make.
    fn inputs_of(
        host: *AppsHost,
        arena: std.mem.Allocator,
        kept: *[addresses.entries_max]addresses.Entry,
    ) !apps_prepare.Inputs {
        std.debug.assert(host.mode.options.apps_dir.len > 0);

        const io = host.project.io;
        var options = host.mode.options;

        options.apps_dir = apps_adapter.folder.resolve_dir(io, options.apps_dir);
        options.addresses = try host.addresses_of(arena, kept, options);
        options.base_url = addresses.base_of(options.addresses) orelse options.base_url;

        return .{
            .gpa = host.gpa,
            .io = io,
            .index = host.index,
            .dir = options.apps_dir,
            .slots = try host.slot_sources(arena),
            .options = options,
            .now_ms = sdk.context.wall_clock_ms(io),
        };
    }

    /// A load refused: its folder's stamp kept, so the watch waits for the next change.
    fn refused_now(host: *AppsHost) void {
        std.debug.assert(host.mode.options.apps_dir.len > 0);

        const io = host.project.io;
        const dir = apps_adapter.folder.resolve_dir(io, host.mode.options.apps_dir);

        host.stamp = apps_watch.stamp_of(io, dir) orelse 0;
    }

    /// Compiled apps tried against the database, then swapped in; let go when refused, the
    /// apps before still serving.
    fn go_live(
        host: *AppsHost,
        prepared: *apps_prepare.Prepared,
        given: []const addresses.Entry,
    ) !void {
        std.debug.assert(prepared.apps.len == prepared.source.specs.len);

        host.try_dynamic(prepared.apps) catch |err| {
            prepared.deinit(host.gpa);
            host.refused_now();
            return err;
        };

        try host.install(prepared, given);
    }

    /// On the loop's turns: the components' build and the compile beside the loop looked at,
    /// and the load gone on with once each is done. What did not build or load is said, the
    /// apps before still serving.
    pub fn tick(host: *AppsHost) void {
        std.debug.assert(host.beside);

        if (host.preparing) |preparing| {
            if (preparing.done.load(.acquire)) {
                host.preparing = null;
                host.compiled_beside(preparing);
            }

            return;
        }

        const io = host.project.io;
        const state = host.lowering.look(io) catch |err| {
            report.err("publr: the apps' components did not build: {s}", .{@errorName(err)});
            host.reason.set("the apps' components did not build: {s}", .{@errorName(err)});
            host.lowering.end();
            host.ended(err);
            return;
        };

        switch (state) {
            .idle, .lowering => return,
            .failed => {
                host.refused_now();
                host.lowering.failed_stamp = host.stamp;
                host.reason.set("[{s}] its interactive components did not build", .{
                    host.lowering.failed(),
                });
                not_loaded(host, error.AppsRefused);
            },
            .ready => host.swap() catch |err| {
                if (err != error.BeingMade) {
                    not_loaded(host, err);
                }
            },
        }
    }

    /// The apps compiled beside the loop: tried and swapped in, or why not said.
    fn compiled_beside(host: *AppsHost, preparing: *apps_prepare.Preparing) void {
        std.debug.assert(host.preparing == null);

        defer preparing.destroy();

        var apps = preparing.finish() catch |err| {
            host.reason.set("{s}", .{preparing.reason.text()});
            host.refused_now();
            return not_loaded(host, err);
        };

        host.go_live(&apps, preparing.inputs.options.addresses) catch |err| {
            return not_loaded(host, err);
        };

        host.ended(null);
    }

    fn not_loaded(host: *AppsHost, err: anyerror) void {
        std.debug.assert(host.beside);

        host.ended(err);

        const reason = if (host.reason.len > 0) host.reason.text() else @errorName(err);

        report.warn_reason(reason, "publr: the apps did not load ({s}); " ++
            "what loaded before still serves", .{@errorName(err)});
    }

    /// The apps' interactive components built where they changed since (a merge or a push
    /// brings their sources, never what was built from them), as `serve` does when it starts.
    fn build_interactive(host: *AppsHost) !void {
        std.debug.assert(host.mode.options.apps_dir.len > 0);

        const db_path = host.project.db_path;

        if (db_path.len == 0) {
            return;
        }

        const io = host.project.io;
        var arena_state = std.heap.ArenaAllocator.init(host.gpa);
        defer arena_state.deinit();

        const dir = apps_adapter.folder.resolve_dir(io, host.mode.options.apps_dir);
        const place: apps_interactive.Place = .{
            .io = io,
            .arena = arena_state.allocator(),
        };

        if (!try apps_interactive.build_in(place, db_path, dir)) {
            host.reason.set("the apps' interactive components did not build", .{});
            return error.AppsRefused;
        }
    }

    /// What the apps' provider slots draw from: the compiled-in plugins' providers and
    /// components, and the installed ones'.
    fn slot_sources(
        host: *const AppsHost,
        arena: std.mem.Allocator,
    ) !apps_adapter.provider_slots.Sources {
        std.debug.assert(host.project.connection.transaction_depth == 0);

        return apps_adapter.provider_slots.sources(arena, host.project.sandboxed_plugins);
    }

    /// Each app's dynamic pages and islands rendered once aside, for a visitor nobody knows, and
    /// one page of each template that changed since the app was served
    /// (`apps/tried.zig`): one that throws refuses the folder, the apps before still serving.
    fn try_dynamic(host: *AppsHost, apps: []apps_adapter.App) !void {
        std.debug.assert(apps.len <= apps_adapter.spec.apps_max);
        std.debug.assert(host.project.connection.transaction_depth == 0);

        const tried = apps_adapter.tried;

        for (apps) |*app| {
            if (!try tried.dynamic_templates(host.project, app, &host.reason)) {
                return error.AppsRefused;
            }

            const before = host.served(app.spec.name);

            if (!try tried.changed_static_templates(host.project, app, before, &host.reason)) {
                return error.AppsRefused;
            }
        }
    }

    /// The app of that name as it is served now; null when none is.
    fn served(host: *const AppsHost, name: []const u8) ?*const apps_adapter.App {
        std.debug.assert(name.len > 0);

        for (host.apps) |*app| {
            if (std.mem.eql(u8, app.spec.name, name)) {
                return app;
            }
        }

        return null;
    }

    /// This site's entries of `addresses.zon` at the top of the apps folder: the apps given
    /// an address of their own. None without the file; a broken one refuses the apps.
    fn addresses_of(
        host: *AppsHost,
        arena: std.mem.Allocator,
        kept: *[addresses.entries_max]addresses.Entry,
        options: apps_adapter.Options,
    ) ![]const addresses.Entry {
        std.debug.assert(options.apps_dir.len > 0);
        std.debug.assert(options.base_url.len > 0);

        const path = try std.fs.path.join(arena, &.{ options.apps_dir, "addresses.zon" });
        const limit: std.Io.Limit = .limited(64 << 10);
        const cwd = std.Io.Dir.cwd();
        const read = cwd.readFileAllocOptions(host.project.io, path, arena, limit, .of(u8), 0);
        const text = read catch |err| switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
        const entries = addresses.parse(arena, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidAddresses => {
                host.reason.set("addresses.zon: an entry is not .site, .app and .url", .{});
                return error.AppsRefused;
            },
        };
        const own = addresses.of_site(entries, options.base_url, kept);

        if (addresses.problem(own, options.base_url)) |problem| {
            host.reason.set("addresses.zon: {s}", .{problem});
            return error.AppsRefused;
        }

        return own;
    }

    /// Where the site answers now: the address `addresses.zon` gives it, else its `--url`. The
    /// site's origin, which the admin's links to the site, sign-in and the tools' addresses
    /// read, follows it; a site with no admin of its own has none to follow.
    fn site_address(host: *AppsHost, own: []const addresses.Entry) []const u8 {
        std.debug.assert(host.mode.options.base_url.len > 0);

        const project = host.project;
        const started = host.mode.options.base_url;
        const given = addresses.base_of(own) orelse started;
        const moved = !std.ascii.eqlIgnoreCase(model_app.origin_of(given), project.site_origin);

        std.debug.assert(given.len <= host.base_buffer.len);

        @memcpy(host.base_buffer[0..given.len], given);
        host.base_len = @intCast(given.len);

        const kept = host.address();

        // A site with no admin of its own (the browser build) has no origin to follow.
        if (project.site_origin.len == 0 or !moved) {
            return kept;
        }

        const origins: outside.Origins = .{
            .site = model_app.origin_of(kept),
            .admin = project.admin_origin,
            .started = model_app.origin_of(started),
        };
        var rule = outside.rule_of(
            registry.hosted,
            origins.site,
            outside.hosts_of(origins, &host.own_hosts),
        );

        rule.own_addresses = project.outside.own_addresses;
        rule.egress = project.outside.egress;
        project.outside = rule;
        project.site_origin = origins.site;

        if (host.follower) |*follower| {
            follower.moved(kept, origins);
        }

        std.debug.assert(std.mem.eql(u8, kept, given));

        return kept;
    }

    /// The site's whole address now, its path included: where people and agents reach it.
    pub fn address(host: *const AppsHost) []const u8 {
        std.debug.assert(host.mode.options.base_url.len > 0);

        if (host.base_len == 0) {
            return host.mode.options.base_url;
        }

        return host.base_buffer[0..host.base_len];
    }

    /// At startup, with no apps before them: the folder's apps compiled here and swapped in.
    fn open(host: *AppsHost) !void {
        std.debug.assert(host.apps.len == 0);

        const io = host.project.io;

        // Kept before the apps are read, so the watch sees the change that corrects apps
        // that do not open.
        host.dir = apps_adapter.folder.resolve_dir(io, host.mode.options.apps_dir);
        host.stamp = apps_watch.stamp_of(io, host.dir) orelse 0;

        var arena_state = std.heap.ArenaAllocator.init(host.gpa);
        defer arena_state.deinit();

        var kept: [addresses.entries_max]addresses.Entry = undefined;
        const inputs = try host.inputs_of(arena_state.allocator(), &kept);
        var compiled = try apps_prepare.prepare(inputs, &host.reason);

        try host.install(&compiled, inputs.options.addresses);
    }

    /// Compiled apps made the ones served, in one step: those before let go, the site's
    /// address followed (`given`), each app's options pointed at what lasts. Then each app's
    /// folder under `--out` is brought up to date: its pages built ahead of time (`.isr` pages
    /// on their first visit), or under `--dev` only made ready for pages built on their first
    /// visit; under `--dynamic` none is opened, and nothing is built or served from a build.
    fn install(
        host: *AppsHost,
        compiled: *apps_prepare.Prepared,
        given: []const addresses.Entry,
    ) !void {
        std.debug.assert(compiled.apps.len == compiled.source.specs.len);

        const io = host.project.io;

        host.close();
        // Served again, also after a start that found them broken; not when the rest fails,
        // the apps before being gone.
        host.project.apps_failed = false;
        errdefer host.project.apps_failed = true;

        host.dir = apps_adapter.folder.resolve_dir(io, host.mode.options.apps_dir);
        host.stamp = compiled.stamp;

        const base = host.site_address(given);
        const specs = compiled.source.specs;

        host.source = compiled.source;
        host.apps = compiled.apps;
        compiled.* = undefined;

        for (host.apps) |*app| {
            app.options.output_dir = host.mode.options.output_dir;
            app.options.apps_dir = host.dir;
            app.options.base_url = base;
            app.options.diagnostic = &host.reason;
            app.options.clear_beside = host.beside;
        }

        if (specs.len == 0) {
            return;
        }

        const project = host.project;

        apps_adapter.load.install(project, specs, host.apps, host.gpa, base);

        if (!host.mode.serves) {
            return;
        }

        try host.serve_builds();
        // Loaded from the folder: anything a CDN keeps of these apps may be stale now.
        apps_adapter.edge.publish_apps(project);
        host.announce(specs);
    }

    /// `apps.loaded` for each app, as the system: what a plugin recording structure changes
    /// sees when the folder's apps went live.
    fn announce(host: *AppsHost, specs: []const apps_adapter.spec.Spec) void {
        std.debug.assert(specs.len == host.apps.len);

        var arena_state = std.heap.ArenaAllocator.init(host.gpa);
        defer arena_state.deinit();

        var ctx = identity.context(host.project, arena_state.allocator(), .system);

        for (specs) |spec| {
            registry.SDK.announce(&ctx, sdk.AppsLoaded, .{
                .app = spec.name,
            });
        }
    }

    fn serve_builds(host: *AppsHost) !void {
        std.debug.assert(host.project.apps.len == host.apps.len);

        if (host.mode.options.dynamic) {
            std.debug.print("publr: --dynamic: every page drawn per request, nothing built\n", .{});

            return;
        }

        // A page a change dropped stays so: its first visit builds it.
        const refreshed = try build_command.bring_up_to_date(host.project, false, .as_served);

        if (host.mode.options.dev) {
            std.debug.print("publr: --dev: building each page on its first visit into ./{s}/\n", .{
                host.mode.options.output_dir,
            });
        } else {
            build_command.announce(refreshed, host.mode.options.output_dir);
        }

        // What the index already knows is drawn for each visitor; under `--dev` a page found
        // so on its first visit is said then.
        build_command.name_dynamic_pages(host.project);
    }

    /// What the `apps` operations reach: the folder, and `reload` with its reason.
    pub fn folder(host: *AppsHost) sdk.context.AppsFolder {
        std.debug.assert(host.mode.options.apps_dir.len > 0);

        const dir = if (host.dir.len > 0)
            host.dir
        else
            apps_adapter.folder.resolve_dir(host.project.io, host.mode.options.apps_dir);

        return .{
            .context = host,
            .dir = dir,
            .reload = &reload_reason,
            .warnings = &warnings,
            .pages = &site_pages,
        };
    }

    /// Every page of every app that built, as the sitemap lists them.
    fn site_pages(
        context: *anyopaque,
        arena: std.mem.Allocator,
    ) anyerror![]const sdk.context.SitePage {
        const host: *AppsHost = @ptrCast(@alignCast(context));

        std.debug.assert(host.apps.len <= apps_adapter.spec.apps_max);

        var found: std.ArrayList(sdk.context.SitePage) = .empty;

        for (host.project.apps) |*app| {
            if (app.program == null or !app.build_ready) {
                continue;
            }

            const pages = try apps_adapter.build.site_pages(app, host.project, arena);

            try found.appendSlice(arena, pages);
        }

        return found.items;
    }

    fn warnings(context: *anyopaque, arena: std.mem.Allocator) anyerror![]const []const u8 {
        const host: *AppsHost = @ptrCast(@alignCast(context));

        std.debug.assert(host.apps.len <= apps_adapter.spec.apps_max);

        return apps_adapter.loaded_warnings(arena, host.apps);
    }

    fn reload_reason(context: *anyopaque) ?[]const u8 {
        const host: *AppsHost = @ptrCast(@alignCast(context));

        std.debug.assert(host.apps.len <= apps_adapter.spec.apps_max);

        host.load() catch |err| {
            if (err == error.BeingMade) {
                return sdk.context.AppsFolder.being_made;
            }

            return if (host.reason.len > 0) host.reason.text() else @errorName(err);
        };

        return host.unbuilt();
    }

    /// An app that loaded but did not build, and why: its pages answer 503 until a build
    /// succeeds, so a load that leaves one so is no success. Null when every app built.
    pub fn unbuilt(host: *AppsHost) ?[]const u8 {
        std.debug.assert(host.apps.len <= apps_adapter.spec.apps_max);
        std.debug.assert(host.reason.len <= report.message_len_max);

        for (host.apps) |*app| {
            if (app.build_ready) {
                continue;
            }

            host.failure.set("app {s} did not build, so its pages answer 503: {s}", .{
                app.spec.name,
                host.reason.text(),
            });

            return host.failure.text();
        }

        return null;
    }

    /// A compile still running beside the loop waited for and let go: the server stops.
    fn let_go_preparing(host: *AppsHost) void {
        std.debug.assert(host.apps.len <= apps_adapter.spec.apps_max);

        const preparing = host.preparing orelse return;

        host.preparing = null;
        defer preparing.destroy();

        // Dropped error: what did not compile is let go with the rest.
        var compiled = preparing.finish() catch return;

        compiled.deinit(host.gpa);
    }

    pub fn close(host: *AppsHost) void {
        std.debug.assert(host.apps.len <= apps_adapter.spec.apps_max);

        host.lowering.end();
        host.let_go_preparing();
        apps_adapter.load.close(host.project);

        if (host.apps.len > 0) {
            host.gpa.free(host.apps);
            host.apps = &.{};
        }

        if (host.source) |*source| {
            source.deinit();
            host.source = null;
        }
    }
};

test {
    _ = apps_watch;
}
