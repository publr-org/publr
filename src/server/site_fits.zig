//! `publr site fits`: whether this Publr still has everything a site uses of it, answered at
//! once from the site's files and its installed plugins. Run by the release the site would
//! move to; nothing is copied, started, migrated or written. `publr site check` opens a copy
//! after it, and the site's own tests come last.

const std = @import("std");
const db = @import("../lib/db.zig");
const report_module = @import("../lib/report.zig");
const model = @import("../model.zig");
const server = @import("../server.zig");
const fit = @import("../operations/plugin/fit.zig");
const features = @import("../template/features.zig");
const folder = @import("../adapters/apps/folder.zig");
const names = @import("publr_wasm").names;
const scan = @import("site_fits/scan.zig");

const Item = model.site_fits.Item;
const Report = model.site_fits.Report;
const version = @import("../publr/version.zig").version;

pub const command = "fits";
pub const help =
    \\Usage: publr [--db <path>] site fits [--json]
    \\
    \\Whether this Publr still has everything the site uses of it: the functions and
    \\directives of its templates, the operations its pages and scripts ask for, and what its
    \\installed plugins need. Only read, at once; `publr site check` opens a copy after it.
    \\Exits 0 when the site fits, 1 when this Publr lacks something it uses.
    \\
    \\  --json             The answer as JSON
    \\  -h, --help         Print this help
    \\
;

/// How many findings of one sort are named; the rest are counted.
const items_max: u32 = 200;
const files_max: u32 = 20_000;
const file_bytes_max: u32 = 4 << 20;
const module_bytes_max: u32 = 64 << 20;
const plugins_max: u32 = 1024;

pub fn handles(args: []const []const u8) bool {
    std.debug.assert(args.len > 0);

    return args.len > 1 and std.mem.eql(u8, args[0], "site") and
        std.mem.eql(u8, args[1], command);
}

pub fn run(
    init: std.process.Init,
    out: *std.Io.Writer,
    db_path: [:0]const u8,
    args: []const []const u8,
) !u8 {
    std.debug.assert(handles(args));
    std.debug.assert(db_path.len > 0);

    var json = false;

    for (args[2..]) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try out.writeAll(help);
            return 0;
        } else {
            report_module.err("publr site fits: unknown argument {s}", .{arg});
            try out.writeAll(help);
            return 2;
        }
    }

    if (!server.exists(init.io, db_path)) {
        report_module.err("publr site fits: no site here ({s})", .{db_path});
        return 2;
    }

    const answer = try look(init, db_path, "apps");

    if (json) {
        // JSON at the edge: what `--json` prints.
        try std.json.Stringify.value(answer, .{}, out);
        try out.writeAll("\n");
    } else {
        try write(out, answer);
    }

    return @intFromBool(!answer.ok);
}

/// What this Publr lacks of what the site uses, as a check of a copy names its problems.
pub fn problems(arena: std.mem.Allocator, answer: Report) ![]const model.site_check.Problem {
    std.debug.assert(answer.lacking.len <= items_max);

    const listed = try arena.alloc(model.site_check.Problem, answer.lacking.len);

    for (answer.lacking, listed) |item, *problem| {
        problem.* = .{
            .kind = .app,
            .where = if (item.line == 0)
                item.where
            else
                try std.fmt.allocPrint(arena, "{s}:{d}", .{ item.where, item.line }),
            .why = if (item.uses.len == 0)
                item.why
            else
                try std.fmt.allocPrint(arena, "uses {s}: {s}", .{ item.uses, item.why }),
        };
    }

    return listed;
}

/// What `after` (the files in `apps`, with the plugins moved along) asks of a plugin that no
/// longer has it, and `before` (the site as it is) does not name: each operation once a file.
pub fn dropped(
    arena: std.mem.Allocator,
    before: []const Item,
    after: []const Item,
    apps: []const u8,
) ![]const model.site_check.Problem {
    std.debug.assert(apps.len > 0);

    var found: std.ArrayList(model.site_check.Problem) = .empty;

    for (after) |item| {
        const there = for (before) |one| {
            if (std.mem.eql(u8, one.uses, item.uses)) {
                break true;
            }
        } else false;

        if (there) {
            continue;
        }

        const inside = if (std.mem.startsWith(u8, item.where, apps))
            item.where[apps.len..]
        else
            item.where;

        try found.append(arena, .{
            .kind = .app,
            .where = try std.fmt.allocPrint(arena, "apps{s}:{d}", .{ inside, item.line }),
            .why = try std.fmt.allocPrint(arena, "uses {s}: {s}", .{ item.uses, item.why }),
        });
    }

    std.debug.assert(found.items.len <= after.len);

    return found.items;
}

const Found = struct {
    arena: std.mem.Allocator,
    lacking: std.ArrayList(Item) = .empty,
    leaving: std.ArrayList(Item) = .empty,
    plugins: std.ArrayList(Item) = .empty,
    broken: std.ArrayList(Item) = .empty,
    unread: std.ArrayList(Item) = .empty,
    more: u32 = 0,
    files: u32 = 0,
    /// The installed plugins' operations, by name.
    operations: std.StringHashMapUnmanaged(void) = .empty,
    /// The plugin each namespace of theirs belongs to, with its version.
    namespaces: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn add(found: *Found, list: *std.ArrayList(Item), item: Item) !void {
        std.debug.assert(item.where.len > 0);
        std.debug.assert(list.items.len <= items_max);

        if (list.items.len == items_max) {
            found.more += 1;
            return;
        }

        try list.append(found.arena, item);
    }
};

/// The site whose database is at `db_path` and whose apps are in `apps`.
pub fn look(init: std.process.Init, db_path: [:0]const u8, apps: []const u8) !Report {
    std.debug.assert(db_path.len > 0);

    var found: Found = .{
        .arena = init.arena.allocator(),
    };
    const plugins = try read_plugins(init.io, db_path, &found);

    try read_apps(init.io, apps, &found);

    return .{
        .publr = version,
        .ok = found.lacking.items.len == 0,
        .lacking = found.lacking.items,
        .leaving = found.leaving.items,
        .plugins = found.plugins.items,
        .broken = found.broken.items,
        .unread = found.unread.items,
        .more = found.more,
        .files_read = found.files,
        .plugins_read = plugins,
    };
}

pub const PluginRow = struct {
    name: []const u8,
    hash: []const u8,
    manifest: []const u8,
    enabled: bool,
};

/// Each installed plugin as its row and its module say what it uses. Answers how many run.
fn read_plugins(io: std.Io, db_path: [:0]const u8, found: *Found) !u32 {
    std.debug.assert(db_path.len > 0);

    const data = std.fs.path.dirname(db_path) orelse ".";
    var count: u32 = 0;

    for (try plugin_rows(found.arena, db_path)) |row| {
        if (!row.enabled) {
            continue;
        }

        count += 1;
        try read_plugin(io, data, row, found);
    }

    return count;
}

/// A database from before plugins were installed has none; what it holds is never changed.
pub fn plugin_rows(arena: std.mem.Allocator, db_path: [:0]const u8) ![]const PluginRow {
    var runtime = try db.Runtime.init(.{});
    defer runtime.deinit();
    var connection = try db.Db.open(&runtime, db_path, .{
        .busy_timeout_ms = db.busy_timeout_ms,
    });
    defer connection.close();

    var there = try connection.prepare(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'sandboxed_plugins'",
    );
    defer there.finalize();

    if (!try there.step()) {
        return &.{};
    }

    var select = try connection.prepare("SELECT name, hash, manifest, enabled " ++
        "FROM sandboxed_plugins ORDER BY name LIMIT ?1");
    defer select.finalize();

    try select.bind_int(1, plugins_max);

    var rows: std.ArrayList(PluginRow) = .empty;

    while (try select.step()) {
        try rows.append(arena, try select.read(PluginRow, arena));
    }

    std.debug.assert(rows.items.len <= plugins_max);

    return rows.items;
}

/// What a manifest says of its operations, beside what it needs.
const Offers = struct {
    operations: []const struct {
        name: []const u8,
    } = &.{},
};

fn read_plugin(io: std.Io, data: []const u8, row: PluginRow, found: *Found) !void {
    std.debug.assert(row.name.len > 0);

    const arena = found.arena;
    const options: std.json.ParseOptions = .{
        .ignore_unknown_fields = true,
    };
    // JSON at the edge: an installed plugin's manifest as its row stores it.
    const said = try std.json.parseFromSliceLeaky(fit.Needs, arena, row.manifest, options);
    // JSON at the edge: the same manifest, for the operations it gives.
    const offers = try std.json.parseFromSliceLeaky(Offers, arena, row.manifest, options);
    const called = try std.fmt.allocPrint(arena, "{s} {s}", .{ said.name, said.version });

    for (offers.operations) |operation| {
        try found.operations.put(arena, operation.name, {});
        try found.namespaces.put(arena, namespace_of(operation.name), called);
    }

    const needs = try fit.with_imports(arena, said, try imports_of(io, arena, data, row.hash));

    if (try fit.refusal(arena, needs)) |refused| {
        return found.add(&found.plugins, .{
            .where = row.name,
            .why = refused.message,
        });
    }

    for (needs.uses) |used| {
        const deprecation = fit.deprecation_of_use(used) orelse continue;

        try found.add(&found.leaving, leaving(row.name, 0, used, deprecation));
    }
}

/// The host functions the plugin's module asks for; none when its file is not there, which
/// is the copy's check to say.
fn imports_of(
    io: std.Io,
    arena: std.mem.Allocator,
    data: []const u8,
    hash: []const u8,
) ![]const []const u8 {
    std.debug.assert(hash.len > 0);

    const path = try std.fmt.allocPrint(arena, "{s}/plugins/{s}.wasm", .{ data, hash });
    const limit: std.Io.Limit = .limited(module_bytes_max);
    const module = std.Io.Dir.cwd().readFileAlloc(io, path, arena, limit) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };

    return names.imported_functions(arena, module, "env");
}

fn namespace_of(operation: []const u8) []const u8 {
    std.debug.assert(operation.len > 0);

    return operation[0 .. std.mem.lastIndexOfScalar(u8, operation, '.') orelse operation.len];
}

fn leaving(where: []const u8, line: u32, uses: []const u8, gone: fit.Deprecation) Item {
    std.debug.assert(gone.removed_on.len > 0);

    return .{
        .where = where,
        .line = line,
        .uses = uses,
        .why = "on its way out",
        .removed_on = gone.removed_on,
        .instead = gone.instead,
        .migration = gone.migration,
    };
}

pub const Sort = enum {
    template,
    helper,
    script,
    settings,
};

/// What the file at `path` (inside `apps/`) is read as; null for one that uses nothing.
pub fn sort_of(path: []const u8) ?Sort {
    std.debug.assert(path.len > 0);

    const ending = std.fs.path.extension(path);

    if (std.mem.indexOf(u8, path, "node_modules") != null) {
        return null;
    }

    if (std.mem.eql(u8, std.fs.path.basename(path), "app.zon")) {
        return .settings;
    }

    if (std.mem.eql(u8, ending, ".publr")) {
        return .template;
    }

    for ([_][]const u8{ ".js", ".mjs", ".ts", ".jsx", ".tsx", ".ptsx" }) |script| {
        if (!std.mem.eql(u8, ending, script)) {
            continue;
        }

        const browser = std.mem.indexOf(u8, path, "/public/") != null or
            std.mem.indexOf(u8, path, "/interactive/") != null;

        return if (browser) .script else .helper;
    }

    return null;
}

fn read_apps(io: std.Io, apps: []const u8, found: *Found) !void {
    std.debug.assert(apps.len > 0);

    var root = std.Io.Dir.cwd().openDir(io, apps, .{
        .iterate = true,
    }) catch |err| switch (err) {
        // A site with no pages of its own.
        error.FileNotFound => return,
        else => return err,
    };
    defer root.close(io);
    var walker = try root.walk(found.arena);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or found.files == files_max) {
            continue;
        }

        const sort = sort_of(entry.path) orelse continue;
        const where = try std.fs.path.join(found.arena, &.{ apps, entry.path });

        found.files += 1;

        if (sort == .settings) {
            try read_settings(io, apps, std.fs.path.dirname(entry.path) orelse "", where, found);
            continue;
        }

        const source = try root.readFileAlloc(
            io,
            entry.path,
            found.arena,
            .limited(file_bytes_max),
        );

        try read_source(where, source, if (sort == .script) .script else .template, found);
    }
}

fn read_settings(
    io: std.Io,
    apps: []const u8,
    app: []const u8,
    where: []const u8,
    found: *Found,
) !void {
    std.debug.assert(where.len > 0);

    // `app.zon` sits in an app's own folder; deeper it is a file like any other.
    if (app.len == 0 or std.mem.indexOfScalar(u8, app, '/') != null) {
        return;
    }

    var reason: report_module.Reason = .{};
    const path = try std.fs.path.join(found.arena, &.{ apps, app });

    _ = folder.read_config(found.arena, io, path, app, &reason) catch |err| {
        if (err != error.InvalidApp) {
            return err;
        }

        const said = try found.arena.dupe(u8, std.mem.trim(u8, reason.text(), " \n"));

        std.mem.replaceScalar(u8, said, '\n', ' ');

        return found.add(&found.lacking, .{
            .where = where,
            .why = said,
        });
    };
}

fn read_source(where: []const u8, source: []const u8, part: scan.Part, found: *Found) !void {
    std.debug.assert(where.len > 0);

    for (try scan.uses(found.arena, source, part)) |use| {
        switch (use.kind) {
            .function => try judge_feature(where, use, function_of(use.name), found),
            .directive => try judge_feature(where, use, features.other_named(use.name), found),
            .operation => try judge_operation(where, use, found),
            .unread => try found.add(&found.unread, .{
                .where = where,
                .line = use.line,
                .why = "the operation's name is put together while the page runs",
            }),
        }
    }
}

fn function_of(name: []const u8) ?features.Feature {
    std.debug.assert(name.len > 0);

    return features.function_named(name[std.mem.lastIndexOfScalar(u8, name, '.').? + 1 ..]);
}

fn judge_feature(
    where: []const u8,
    use: scan.Use,
    feature: ?features.Feature,
    found: *Found,
) !void {
    std.debug.assert(use.line > 0);

    const known = feature orelse return found.add(&found.lacking, .{
        .where = where,
        .line = use.line,
        .uses = use.name,
        .why = "templates have no such thing in Publr " ++ version,
    });
    const gone = known.deprecated orelse return;

    try found.add(&found.leaving, .{
        .where = where,
        .line = use.line,
        .uses = use.name,
        .why = "on its way out",
        .removed_on = gone.removed_on,
        .instead = gone.instead,
        .migration = gone.migration,
    });
}

fn judge_operation(where: []const u8, use: scan.Use, found: *Found) !void {
    std.debug.assert(use.name.len > 0);

    // A plugin here answers for its own names.
    if (found.operations.contains(use.name)) {
        return;
    }

    if (found.namespaces.get(namespace_of(use.name))) |plugin| {
        return found.add(&found.broken, .{
            .where = where,
            .line = use.line,
            .uses = use.name,
            .why = try std.fmt.allocPrint(found.arena, "{s} has no such operation", .{plugin}),
        });
    }

    const used = try std.fmt.allocPrint(found.arena, "call:{s}", .{use.name});

    if (fit.deprecation_of_use(used)) |gone| {
        return found.add(&found.leaving, leaving(where, use.line, use.name, gone));
    }

    if ((try fit.lacking(found.arena, &.{used})).len > 0) {
        try found.add(&found.lacking, .{
            .where = where,
            .line = use.line,
            .uses = use.name,
            .why = "Publr " ++ version ++ " has no such operation",
        });
    }
}

fn write(out: *std.Io.Writer, answer: Report) !void {
    std.debug.assert(answer.publr.len > 0);

    try out.print("read       {d} files, {d} plugins, against Publr {s}\n", .{
        answer.files_read,
        answer.plugins_read,
        answer.publr,
    });
    try write_items(out, "missing   ", answer.lacking);
    try write_items(out, "leaving   ", answer.leaving);
    try write_items(out, "plugin    ", answer.plugins);
    try write_items(out, "broken now", answer.broken);
    try write_items(out, "not read  ", answer.unread);

    if (answer.more > 0) {
        try out.print("           and {d} more\n", .{answer.more});
    }

    const said = if (!answer.ok)
        "lacks something this site uses"
    else if (answer.plugins.len > 0)
        "has everything the site's own files use; the plugins above need another version"
    else
        "has everything this site uses";

    try out.print("Publr {s} {s}.\n", .{ answer.publr, said });
}

pub fn write_items(out: *std.Io.Writer, label: []const u8, items: []const Item) !void {
    std.debug.assert(label.len == 10);
    std.debug.assert(items.len <= items_max);

    for (items) |item| {
        try out.print("{s} {s}", .{ label, item.where });

        if (item.line > 0) {
            try out.print(":{d}", .{item.line});
        }

        if (item.uses.len > 0) {
            try out.print(" uses {s}", .{item.uses});
        }

        try out.print(": {s}", .{item.why});

        if (item.removed_on.len > 0) {
            try out.print(", removed on {s}", .{item.removed_on});
        }

        if (item.instead.len > 0) {
            try out.print("; write {s} instead", .{item.instead});
        }

        try out.writeAll("\n");
    }
}

test "a function Publr lacks stops the site; a plugin's own missing operation was broken before" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var found: Found = .{
        .arena = arena_state.allocator(),
    };

    try found.operations.put(found.arena, "orders.add", {});
    try found.namespaces.put(found.arena, "orders", "orders 1.2.0");
    try read_source("apps/shop/content/index.publr",
        \\---
        \\const teas = Publr.build.getCollection('tea');
        \\const gone = Publr.build.takenAway('tea');
        \\---
        \\<form action="/_actions/app.orders.add"><form action="/_actions/app.orders.sell">
        \\<a href="/api/record.vanished">core's own</a><a href="/api/record.list?type=tea">
        \\<a href="/_actions/app.somewhere.else">a plugin that is not here</a>
    , .template, &found);

    try std.testing.expectEqual(2, found.lacking.items.len);
    try std.testing.expectEqualStrings("Publr.build.takenAway", found.lacking.items[0].uses);
    try std.testing.expectEqual(3, found.lacking.items[0].line);
    try std.testing.expectEqualStrings("record.vanished", found.lacking.items[1].uses);
    try std.testing.expectEqual(1, found.broken.items.len);
    try std.testing.expectEqualStrings(
        "orders 1.2.0 has no such operation",
        found.broken.items[0].why,
    );
}

test "what a plugin's next version dropped is named; what it never had is not" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const never: Item = .{
        .where = "apps/shop/content/a.publr",
        .line = 3,
        .uses = "orders.sell",
        .why = "orders 1.2.0 has no such operation",
    };
    const now: Item = .{
        .where = "/copy/site/apps/shop/public/shop.js",
        .line = 9,
        .uses = "orders.add",
        .why = "orders 2.0.0 has no such operation",
    };
    const found = try dropped(
        arena_state.allocator(),
        &.{never},
        &.{ never, now },
        "/copy/site/apps",
    );

    try std.testing.expectEqual(1, found.len);
    try std.testing.expectEqualStrings("apps/shop/public/shop.js:9", found[0].where);
    try std.testing.expectEqualStrings(
        "uses orders.add: orders 2.0.0 has no such operation",
        found[0].why,
    );
}

test "browser files are scripts, helpers and templates are read whole, the rest is left" {
    try std.testing.expectEqual(Sort.script, sort_of("shop/public/shop.js").?);
    try std.testing.expectEqual(Sort.script, sort_of("shop/interactive/Cart.ptsx").?);
    try std.testing.expectEqual(Sort.helper, sort_of("shop/lib/money.ts").?);
    try std.testing.expectEqual(Sort.template, sort_of("shop/content/index.publr").?);
    try std.testing.expectEqual(Sort.settings, sort_of("shop/app.zon").?);
    try std.testing.expect(sort_of("shop/public/logo.svg") == null);
    try std.testing.expect(sort_of("shop/node_modules/x/index.js") == null);
}

test {
    _ = scan;
}
