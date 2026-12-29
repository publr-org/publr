const std = @import("std");
const cleared = @import("cleared.zig");
const report = @import("../../lib/report.zig");
const jit = @import("publr_jit");
const engine = @import("../../template.zig");
const deps = @import("../../lib/deps.zig");
const model_app = @import("../../model/app.zig");
const spec_module = @import("spec.zig");
const fingerprint = @import("fingerprint.zig");
const kept_fonts = @import("kept_fonts.zig");
const middleware = @import("middleware.zig");
const sheet = @import("sheet.zig");
const utility_names = @import("utility_names.zig");

pub const Spec = spec_module.Spec;
pub const Asset = fingerprint.Asset;
pub const version_len = fingerprint.version_len;
pub const assets_max = fingerprint.assets_max;
pub const minify = spec_module.minify;
pub const output_dir_default = "output";
pub const apps_dir_default = spec_module.public_dir;
pub const base_url_default = "http://127.0.0.1:8080";
pub const url_len_max: u32 = 2048;

/// The pages and islands a build could not draw, each with why (`publr site check`).
pub const Undrawn = struct {
    arena: std.mem.Allocator,
    list: std.ArrayList(Item) = .empty,
    /// Those past `undrawn_max`, only counted.
    more: u32 = 0,

    pub const Item = struct {
        app: []const u8,
        /// The page's address in the app, or the island's name.
        place: []const u8,
        template: []const u8,
        why: []const u8,
        /// Where a visitor asks for it, base path included; empty when it is not under one.
        visit: []const u8 = "",
    };

    pub fn add(undrawn: *Undrawn, item: Item) error{OutOfMemory}!void {
        std.debug.assert(item.app.len > 0);
        std.debug.assert(item.why.len > 0);

        if (undrawn.list.items.len == undrawn_max) {
            undrawn.more += 1;
            return;
        }

        const arena = undrawn.arena;

        try undrawn.list.append(arena, .{
            .app = try arena.dupe(u8, item.app),
            .place = try arena.dupe(u8, item.place),
            .template = try arena.dupe(u8, item.template),
            .why = try arena.dupe(u8, item.why),
            .visit = try arena.dupe(u8, item.visit),
        });
    }
};

pub const undrawn_max: u32 = 200;

pub const Options = struct {
    /// Where every app's build goes, one folder each: `output/<app>/`.
    output_dir: []const u8 = output_dir_default,
    /// The project's public address; an app's own is derived from it and its mount.
    base_url: []const u8 = base_url_default,
    /// Where each app's `public/` files are read from, `<apps_dir>/<folder>/public`.
    apps_dir: []const u8 = apps_dir_default,
    /// Nothing kept by browsers or a CDN, every placed island tinted, pages built on their
    /// first visit (`on_demand`).
    dev: bool = false,
    /// Pages and static islands built on their first visit, none up front: `serve --dev`.
    /// A page whose name says `.isr` is built so in any case.
    on_demand: bool = false,
    /// Nothing built or served from a build: every page and static island drawn per request,
    /// as `--dev` otherwise: `serve --dynamic`, for telling a build problem from a page's own.
    dynamic: bool = false,
    /// How long a CDN in front may keep a built page or static island
    /// (`CDN-Cache-Control`), when it purges them as they change; 0 for no CDN, so they
    /// are kept no longer than a browser keeps them.
    edge_max_age: u32 = 0,
    /// `[DEPS]` lines on stderr for every rebuild.
    log: bool = false,
    /// The apps whoever runs the site gave an address of their own (`addresses.zon`, this
    /// site's entries): each answers on its host alone, at its root.
    addresses: []const model_app.addresses.Entry = &.{},
    /// Where a build keeps the pages and islands it cannot draw, going on with the rest;
    /// null: the first one ends the app's build.
    undrawn: ?*Undrawn = null,
    /// Caller-owned storage for the cause, including across failed startup cleanup.
    diagnostic: ?*report.Reason = null,
    /// What an earlier build left is moved aside and deleted beside (`cleared.zig`): `serve`,
    /// whose loop never waits for the disk; a build on the command line clears it in place.
    clear_beside: bool = false,
};

pub fn valid_options(options: Options) bool {
    std.debug.assert(output_dir_default.len > 0);

    if (options.output_dir.len == 0 or options.apps_dir.len == 0) {
        return false;
    }

    if (options.base_url.len > url_len_max / 2) {
        return false;
    }

    if (std.mem.indexOfAny(u8, options.base_url, " \t\r\n") != null) {
        return false;
    }

    const uri = std.Uri.parse(options.base_url) catch return false;

    if (!std.mem.eql(u8, uri.scheme, "http") and !std.mem.eql(u8, uri.scheme, "https")) {
        return false;
    }

    const host = uri.host orelse return false;

    return !host.isEmpty();
}

/// One app as the server holds it: its templates loaded by the engine, its stylesheet
/// compiled by the JIT, its generated client code under one fingerprint, and its output
/// folder. Public files stay on disk outside this state.
/// The most entries the top of an app's output folder holds when a build empties it.
const output_entries_max: u32 = 1 << 20;

pub const App = struct {
    spec: *const Spec,
    gpa: std.mem.Allocator,
    io: std.Io,
    index: *deps.Index,
    /// The app's templates compiled; null for an app with none, which only has middleware.
    program: ?*engine.Program,
    css: []const u8,
    /// Every class the sheet styles by its short name; pages write their classes with it.
    book: jit.Book = undefined,
    /// What the book lives in, made with the stylesheet.
    book_arena: ?*std.heap.ArenaAllocator = null,
    /// Changes when generated client code or the compiled stylesheet changes.
    version: [version_len]u8,
    /// The embedded assets, relative imports between the JS files fingerprinted.
    assets: []const Asset,
    /// The fonts of `public/` whose addresses in the pages carry their hash.
    fonts: []const kept_fonts.Font = &.{},
    /// What `stores.js` imports, transitively: the page preloads them beside it.
    stores_imports: []const []const u8,
    /// Where the app answers: `https://example.com/newsletter`, `https://app.example.com`.
    url: []const u8,
    /// What the app's own URLs start with on its host: the path the project is served under,
    /// then the app's mount (`/environments/dev/newsletter`); empty at the root.
    public_base: []const u8 = "",
    /// Given an address of its own (`Options.addresses`): `url` is that address.
    given: bool = false,
    output: ?std.Io.Dir = null,
    options: Options,
    /// What a build depends on besides the records: the templates, `version` (the
    /// stylesheet and the assets) and the app's address. A folder built under another
    /// stamp is another app, rebuilt whole.
    build_stamp: [version_len]u8,
    /// When the app was last built: `Date.now()` in a page built ahead.
    built_at: i64,
    /// A failed static build must not expose partial output or attempt live rendering.
    build_ready: bool = true,
    retry_revision: u64 = 0,
    /// Asked before anything else on the app's paths: its `middleware.zig`.
    middleware: ?middleware.Middleware,

    pub const Error = engine.LoadError || jit.CompileError || jit.book.BuildError ||
        std.mem.Allocator.Error || std.Io.Writer.Error || error{InvalidOptions};

    /// Loads the app's templates (one that does not load is a startup failure naming the
    /// template) and compiles its stylesheet.
    pub fn init(
        app: *App,
        spec: *const Spec,
        gpa: std.mem.Allocator,
        io: std.Io,
        index: *deps.Index,
        now_ms: i64,
        options: Options,
    ) Error!void {
        if (options.diagnostic) |reason| {
            reason.len = 0;
        }

        if (!valid_options(options)) {
            return error.InvalidOptions;
        }

        std.debug.assert(now_ms >= 0);
        std.debug.assert(spec.name.len > 0);

        app.* = .{
            .spec = spec,
            .gpa = gpa,
            .io = io,
            .index = index,
            .program = null,
            .css = "",
            .version = undefined,
            .assets = &.{},
            .stores_imports = &.{},
            .url = "",
            .options = options,
            .build_stamp = undefined,
            .built_at = now_ms,
            .middleware = spec.middleware,
        };
        try app.load();
        errdefer app.unload();

        app.version = fingerprint.stamp(spec, app.css);
        app.assets = try fingerprint.rewrite(gpa, try app.with_book(), &app.version);
        errdefer fingerprint.free(gpa, app.assets);

        app.stores_imports = try fingerprint.imports_of(gpa, app.assets, "stores.js");
        errdefer gpa.free(app.stores_imports);

        const given = model_app.addresses.url_of(options.addresses, spec.name);

        app.given = given != null;
        app.url = if (given) |own|
            try gpa.dupe(u8, own)
        else
            try url_of(gpa, options.base_url, spec.mount);
        errdefer gpa.free(app.url);

        app.public_base = try std.fmt.allocPrint(gpa, "{s}{s}", .{
            app.link_root(),
            app.mount_path(),
        });
        errdefer gpa.free(app.public_base);

        // The entries live only as long as the load that read them.
        app.options.addresses = &.{};
        app.fonts = try app.read_fonts();
        app.build_stamp = fingerprint.build_stamp(spec, &app.version, app.url, app.fonts);

        std.debug.assert(app.css.len > 0);
    }

    fn read_fonts(app: *const App) error{OutOfMemory}![]const kept_fonts.Font {
        std.debug.assert(app.spec.folder.len > 0);

        var arena_state = std.heap.ArenaAllocator.init(app.gpa);
        defer arena_state.deinit();

        const from = try app.public_dir(arena_state.allocator());

        return kept_fonts.read(app.gpa, app.io, from);
    }

    /// The embedded assets and `class-book.js`, in the book's arena.
    fn with_book(app: *App) Error![]const spec_module.File {
        std.debug.assert(app.book_arena != null);
        std.debug.assert(app.spec.assets.len < assets_max);

        const arena = app.book_arena.?.allocator();
        const files = try arena.alloc(spec_module.File, app.spec.assets.len + 1);

        @memcpy(files[0..app.spec.assets.len], app.spec.assets);
        files[app.spec.assets.len] = .{
            .path = sheet.script_path,
            .data = try sheet.script(arena, &app.book),
        };

        return files;
    }

    /// The templates and the stylesheet.
    fn load(app: *App) Error!void {
        std.debug.assert(app.program == null);
        std.debug.assert(app.css.len == 0);

        if (app.spec.templates.len > 0) {
            var arena_state = std.heap.ArenaAllocator.init(app.gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var diagnostic: engine.Diagnostic = .{
                .arena = arena,
            };
            const loaded = engine.load(
                app.gpa,
                try sources(arena, app.spec),
                &diagnostic,
                engine_options(app.spec),
            );

            app.program = loaded catch |err| {
                if (app.options.diagnostic) |reason| {
                    reason.set("[{s}] {s}", .{ app.spec.name, diagnostic.message });
                }

                return err;
            };
        }

        errdefer app.unload();

        const book_arena = try app.gpa.create(std.heap.ArenaAllocator);

        book_arena.* = .init(app.gpa);
        app.book_arena = book_arena;

        const compiled = try sheet.compile(app.gpa, book_arena.allocator(), app.spec, app.program);

        app.css = compiled.css;
        app.book = compiled.book;
    }

    fn unload(app: *App) void {
        std.debug.assert(app.spec.name.len > 0);

        if (app.css.len > 0) {
            app.gpa.free(app.css);
            app.css = "";
        }

        if (app.book_arena) |arena| {
            arena.deinit();
            app.gpa.destroy(arena);
            app.book_arena = null;
        }

        if (app.program) |program| {
            destroy(app.gpa, program);
            app.program = null;
        }
    }

    pub fn deinit(app: *App) void {
        std.debug.assert(app.css.len > 0);
        std.debug.assert(app.url.len > 0);

        if (app.output) |*dir| {
            dir.close(app.io);
        }

        app.gpa.free(app.url);
        app.gpa.free(app.public_base);
        kept_fonts.free(app.gpa, app.fonts);
        app.gpa.free(app.stores_imports);
        fingerprint.free(app.gpa, app.assets);
        app.unload();
        app.* = undefined;
    }

    /// The compiled templates of an app that has pages.
    pub fn pages(app: *const App) *engine.Program {
        std.debug.assert(app.css.len > 0);
        std.debug.assert(app.program != null);

        return app.program.?;
    }

    /// What the app's own URLs start with on its host: `/newsletter`, or nothing, after the
    /// path the project is served under.
    pub fn base(app: *const App) []const u8 {
        std.debug.assert(app.spec.name.len > 0);
        std.debug.assert(app.public_base.len == 0 or app.public_base[0] == '/');

        return app.public_base;
    }

    /// Whether the app answers on a host of its own: a subdomain, or an address it was given.
    pub fn own_host(app: *const App) bool {
        std.debug.assert(app.url.len > 0);
        std.debug.assert(!app.given or app.spec.name.len > 0);

        return app.given or app.spec.mount == .subdomain;
    }

    /// What the app's own links start with after `link_root`: its mount's path, or nothing
    /// at the root, on a subdomain, or at an address it was given.
    pub fn mount_path(app: *const App) []const u8 {
        std.debug.assert(model_app.valid_mount(app.spec.mount));

        return if (app.given) "" else model_app.base_path(app.spec.mount);
    }

    /// The path before every root path the app's pages hold: the given address's, else the
    /// path the project is served under (`/environments/dev`).
    pub fn link_root(app: *const App) []const u8 {
        std.debug.assert(app.url.len > 0);
        std.debug.assert(app.options.base_url.len > 0);

        return model_app.path_of(if (app.given) app.url else app.options.base_url);
    }

    /// Opens (creating) `<output>/<app>/`: the build writes there and `serve` reads.
    pub fn open_output(app: *App) !void {
        std.debug.assert(app.options.output_dir.len > 0);
        std.debug.assert(app.output == null);

        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try app.output_path(&buffer);

        app.output = try std.Io.Dir.cwd().createDirPathOpen(app.io, path, .{});
    }

    /// `<output>/<app>/` emptied, through the folder the app holds open (created when it
    /// has none): what an earlier build left is gone before this one writes.
    pub fn clear_output(app: *App) !void {
        std.debug.assert(app.options.output_dir.len > 0);

        if (app.output == null) {
            try app.open_output();
        }

        const out = app.output.?;
        var listing = try out.openDir(app.io, ".", .{
            .iterate = true,
        });
        defer listing.close(app.io);

        var arena_state = std.heap.ArenaAllocator.init(app.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var names: std.ArrayList([]const u8) = .empty;
        var iterator = listing.iterate();

        // Listed whole first: a folder changed while it is read may skip entries.
        while (try iterator.next(app.io)) |entry| {
            if (names.items.len == output_entries_max) {
                return error.TooManyOutputEntries;
            }

            try names.append(arena, try arena.dupe(u8, entry.name));
        }

        // In `serve`: moved aside at once and deleted beside, the loop never waiting for the
        // disk. A build on the command line clears it here: nothing is left behind it.
        const output_dir = app.options.output_dir;
        const aside = app.options.clear_beside and
            cleared.move_aside(app.gpa, app.io, output_dir, app.spec.name, out, names.items);

        if (aside) {
            return;
        }

        for (names.items) |name| {
            try out.deleteTree(app.io, name);
        }

        std.debug.assert(app.output != null);
    }

    /// Opens `<output>/<app>/` only when a build already exists there.
    pub fn open_existing_output(app: *App) void {
        std.debug.assert(app.options.output_dir.len > 0);
        std.debug.assert(app.output == null);

        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = app.output_path(&buffer) catch return;

        app.output = std.Io.Dir.cwd().openDir(app.io, path, .{}) catch null;
    }

    fn output_path(app: *const App, buffer: []u8) ![]const u8 {
        std.debug.assert(buffer.len > 0);
        std.debug.assert(app.spec.name.len > 0);

        return std.fmt.bufPrint(buffer, "{s}/{s}", .{ app.options.output_dir, app.spec.name });
    }

    /// `<apps_dir>/<folder>/public`, where the app's public files are read from.
    pub fn public_dir(app: *const App, arena: std.mem.Allocator) ![]const u8 {
        std.debug.assert(app.options.apps_dir.len > 0);
        std.debug.assert(app.spec.folder.len > 0);

        return std.fmt.allocPrint(arena, "{s}/{s}/public", .{
            app.options.apps_dir,
            app.spec.folder,
        });
    }

    pub fn asset(app: *const App, path: []const u8) ?[]const u8 {
        std.debug.assert(path.len > 0);
        std.debug.assert(app.assets.len <= assets_max);

        return fingerprint.find(app.assets, path);
    }

    /// Whether `token` is this app's fingerprint: bytes under that URL can never change.
    pub fn fingerprinted(app: *const App, token: ?[]const u8) bool {
        std.debug.assert(app.version.len == version_len);
        std.debug.assert(app.css.len > 0);

        const asked = token orelse return false;

        return std.mem.eql(u8, asked, &app.version);
    }
};

fn url_of(gpa: std.mem.Allocator, base_url: []const u8, mount: model_app.Mount) ![]const u8 {
    std.debug.assert(base_url.len > 0);
    std.debug.assert(model_app.valid_mount(mount));

    var buffer: [url_len_max]u8 = undefined;
    const written = model_app.url(&buffer, base_url, mount) orelse return error.InvalidOptions;

    return gpa.dupe(u8, written);
}

pub fn engine_options(spec: *const Spec) engine.Options {
    std.debug.assert(spec.name.len > 0);
    std.debug.assert(spec.pjsx_components.len == spec.pjsx_renders.len);

    return .{
        .minify = minify,
        .pjsx = spec.pjsx_components,
        .assets = spec.assets,
        .folder = spec.folder,
        .condition_problem = @import("route_records.zig").problem_of,
    };
}

/// Compiles every app and its stylesheet as `serve` would, with no database: the build runs
/// it (`publr check-apps`), so a template the engine refuses fails the build rather than
/// the first start. A component from a plugin not compiled in stands in as one that draws
/// what it is given, until the plugin is installed. Null when all compile; else why not, in
/// `arena`.
pub fn check_apps(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io) !?[]const u8 {
    std.debug.assert(spec_module.all.len <= spec_module.apps_max);

    const folder = @import("folder.zig");
    const imported = @import("imported.zig");
    const specs = try arena.dupe(Spec, try folder.slotted(arena, io, spec_module.all, .{}));

    for (specs) |*spec| {
        spec.templates = try imported.with_stand_ins(
            arena,
            spec.templates,
            &compiled_in_plugins,
            folder.templates_max,
        );
    }

    return check_specs(gpa, arena, specs, null);
}

/// The compiled-in plugins' names: their components join an app as `serve` joins them.
const compiled_in_plugins = names: {
    const all = @import("../../server/registry.zig").native_plugins.all;
    var out: [all.len][]const u8 = undefined;

    for (all, &out) |Plugin, *slot| {
        slot.* = Plugin.manifest.name;
    }

    const done = out;

    break :names done;
};

/// What the templates of a program do that loads but is likely not meant, each as
/// `[<app>] <template>: <what>`, added to `out`.
pub fn warnings_of(
    arena: std.mem.Allocator,
    app_name: []const u8,
    program: *const engine.Program,
    out: *std.ArrayList([]const u8),
) !void {
    std.debug.assert(app_name.len > 0);
    std.debug.assert(program.templates.len <= engine.templates_max);

    for (program.templates) |template| {
        for (template.warnings) |warning| {
            try out.append(arena, try std.fmt.allocPrint(arena, "[{s}] {s}: {s}", .{
                app_name,
                template.rel,
                warning,
            }));
        }
    }
}

/// What the loaded apps' templates do that loads but is likely not meant: `apps load`'s
/// warnings, each naming the app and the template.
pub fn loaded_warnings(arena: std.mem.Allocator, apps: []const App) ![]const []const u8 {
    std.debug.assert(apps.len <= spec_module.apps_max);

    var out: std.ArrayList([]const u8) = .empty;

    for (apps) |*app| {
        if (app.program) |program| {
            try warnings_of(arena, app.spec.name, program, &out);
        }

        try utility_names.warn(arena, app.spec, app.program, &out);
    }

    std.debug.assert(out.items.len <= 1 << 16);

    return out.items;
}

/// `check_apps` for any apps: the ones a project's folder holds (`publr apps load`). Why one
/// does not load, null when they all do; what they do that loads but is likely not meant
/// goes in `warnings`, when it is given.
pub fn check_specs(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    specs: []const Spec,
    warnings: ?*std.ArrayList([]const u8),
) !?[]const u8 {
    std.debug.assert(engine.templates_max > 0);
    std.debug.assert(specs.len <= spec_module.apps_max);

    for (specs) |*spec| {
        if (try check_app(gpa, arena, spec, warnings)) |problem| {
            return try std.fmt.allocPrint(arena, "[{s}] {s}", .{ spec.name, problem });
        }
    }

    return null;
}

fn check_app(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    spec: *const Spec,
    warnings: ?*std.ArrayList([]const u8),
) !?[]const u8 {
    std.debug.assert(spec.name.len > 0);
    std.debug.assert(spec.assets.len > 0);

    var program: ?*engine.Program = null;
    defer if (program) |loaded| destroy(gpa, loaded);

    if (spec.templates.len > 0) {
        var diagnostic: engine.Diagnostic = .{
            .arena = arena,
        };
        const options = engine_options(spec);

        program = engine.load(gpa, try sources(arena, spec), &diagnostic, options) catch |err| {
            const message = if (diagnostic.message.len > 0)
                diagnostic.message
            else
                @errorName(err);

            return message;
        };

        if (warnings) |out| {
            try warnings_of(arena, spec.name, program.?, out);
        }
    }

    var book_arena = std.heap.ArenaAllocator.init(gpa);
    defer book_arena.deinit();

    const compiled = sheet.compile(gpa, book_arena.allocator(), spec, program) catch |err| {
        return try std.fmt.allocPrint(arena, "the stylesheet: {s}", .{@errorName(err)});
    };

    gpa.free(compiled.css);

    if (warnings) |out| {
        try utility_names.warn(arena, spec, program, out);
    }

    return null;
}

fn destroy(gpa: std.mem.Allocator, program: *engine.Program) void {
    std.debug.assert(program.templates.len > 0);

    program.deinit();
    gpa.destroy(program);
}

/// The app's embedded templates as the engine's sources.
fn sources(arena: std.mem.Allocator, spec: *const Spec) ![]const engine.Source {
    std.debug.assert(engine.templates_max > 0);
    std.debug.assert(spec.templates.len > 0);

    if (spec.templates.len > engine.templates_max) {
        return error.TooManyTemplates;
    }

    const list = try arena.alloc(engine.Source, spec.templates.len);

    for (spec.templates, list) |file, *source| {
        source.* = .{
            .rel = file.path,
            .source = file.data,
            .origin = .app,
        };
    }

    return list;
}

test "options reject empty paths and malformed base addresses" {
    try std.testing.expect(!valid_options(.{
        .output_dir = "",
    }));
    try std.testing.expect(!valid_options(.{
        .apps_dir = "",
    }));

    for ([_][]const u8{
        "",
        "/",
        "///",
        "https://",
        "relative",
        "ftp://example.com",
        "https://example.com\n",
    }) |url| {
        try std.testing.expect(!valid_options(.{
            .base_url = url,
        }));
    }

    try std.testing.expect(valid_options(.{
        .base_url = "https://example.com/site",
    }));
}
