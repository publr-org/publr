//! What no test reached, once a run on a copy made for a site's tests is over: the operations
//! the site's pages, forms and scripts ask for (read from its files as `publr site fits` reads
//! them), the islands its pages place, and the roles it has. Reached is what the tests'
//! browser asked of the site (`/_actions/…`, `/_islands/…`), what the copy's activity log holds
//! from the run, and the roles the tests signed in with or acted as.

const std = @import("std");
const db = @import("../lib/db.zig");
const store = @import("../store.zig");
const site_fits = @import("site_fits.zig");
const scan = @import("site_fits/scan.zig");
const Helpers = @import("test_copy_helpers.zig").Helpers;

const files_max: u32 = 20_000;
const file_bytes_max: u32 = 4 << 20;
/// How many of each sort are named; the rest are counted.
const named_max: u32 = 200;

const Operation = struct {
    name: []const u8,
    /// The first file and line that asks for it.
    where: []const u8,
};

const Set = std.StringArrayHashMapUnmanaged(void);

/// The list, as JSON: `{ operations: [{ name, where }], islands: [...], roles: [...] }`.
pub fn list(
    helpers: *Helpers,
    connection: *db.Db,
    arena: std.mem.Allocator,
    reached: []const []const u8,
    since_ms: i64,
) ![]const u8 {
    std.debug.assert(since_ms >= 0);

    var called: Set = .empty;
    var loaded: Set = .empty;

    for (reached) |path| {
        try take_path(arena, path, &called, &loaded);
    }

    var acted: Set = .empty;

    try from_activity(connection, arena, since_ms, &called, &acted);

    for (helpers.roles.items) |role| {
        try acted.put(arena, role, {});
    }

    const io = helpers.io;
    const apps = try std.fs.path.join(arena, &.{ helpers.folder, "apps" });
    var operations: std.ArrayList(Operation) = .empty;

    for (try operations_of(io, arena, apps)) |one| {
        if (!called.contains(one.name) and operations.items.len < named_max) {
            try operations.append(arena, one);
        }
    }

    var islands: std.ArrayList([]const u8) = .empty;

    for (try islands_of(io, arena, apps)) |key| {
        if (!reached_key(&loaded, key) and islands.items.len < named_max) {
            try islands.append(arena, key);
        }
    }

    var roles: std.ArrayList([]const u8) = .empty;

    for (try store.roles.list(connection, arena)) |role| {
        if (!acted.contains(role.name)) {
            try roles.append(arena, role.name);
        }
    }

    // JSON at the edge: what the runner prints and keeps.
    return std.json.Stringify.valueAlloc(arena, .{
        .operations = operations.items,
        .islands = islands.items,
        .roles = roles.items,
    }, .{});
}

/// `/_actions/app.orders.add` as the operation `orders.add`; `/_islands/bag-count` and
/// `/_islands/?keys=a,b` as the islands they load.
fn take_path(arena: std.mem.Allocator, path: []const u8, called: *Set, loaded: *Set) !void {
    std.debug.assert(path.len > 0);

    if (std.mem.indexOf(u8, path, "/_actions/")) |at| {
        const rest = path[at + "/_actions/".len ..];
        const name = rest[0 .. std.mem.indexOfAny(u8, rest, "?#/") orelse rest.len];

        try called.put(arena, without_app(name), {});
        return;
    }

    const at = std.mem.indexOf(u8, path, "/_islands/") orelse return;
    const rest = path[at + "/_islands/".len ..];

    if (std.mem.indexOf(u8, rest, "keys=")) |keys_at| {
        const keys = rest[keys_at + "keys=".len ..];
        const keys_end = std.mem.indexOfAny(u8, keys, "&#") orelse keys.len;
        var each = std.mem.splitScalar(u8, keys[0..keys_end], ',');

        while (each.next()) |key| {
            if (key.len > 0) {
                try loaded.put(arena, key, {});
            }
        }

        return;
    }

    const key = rest[0 .. std.mem.indexOfAny(u8, rest, "?#") orelse rest.len];

    if (key.len > 0) {
        try loaded.put(arena, key, {});
    }
}

fn without_app(name: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, name, "app.")) name["app.".len..] else name;
}

/// The operations written in the copy's activity log since the run began, nested ones
/// included, and the roles of whoever made them.
fn from_activity(
    connection: *db.Db,
    arena: std.mem.Allocator,
    since_ms: i64,
    called: *Set,
    acted: *Set,
) !void {
    var rows = try connection.prepare(
        "SELECT a.operation, a.calls, COALESCE(GROUP_CONCAT(r.role, ' '), '') FROM activity a " ++
            "LEFT JOIN user_roles r ON r.user_id = a.actor WHERE a.at >= ?1 GROUP BY a.id",
    );
    defer rows.finalize();

    try rows.bind_int(1, since_ms);

    const Row = struct {
        operation: []const u8,
        calls: []const u8,
        roles: []const u8,
    };

    while (try rows.step()) {
        const row = try rows.read(Row, arena);

        try called.put(arena, without_app(row.operation), {});

        var roles = std.mem.tokenizeScalar(u8, row.roles, ' ');

        while (roles.next()) |role| {
            try acted.put(arena, role, {});
        }

        // JSON at the edge: the nested calls, as the log stores their names.
        const parsed = std.json.parseFromSliceLeaky([]const []const u8, arena, row.calls, .{});
        // Dropped error: a list that does not read leaves only its own operation reached; out
        // of memory is kept.
        const nested = parsed catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => &.{},
        };

        for (nested) |name| {
            try called.put(arena, without_app(name), {});
        }
    }
}

/// Each operation the site's pages and scripts ask for by name, with where it is first.
fn operations_of(io: std.Io, arena: std.mem.Allocator, apps: []const u8) ![]const Operation {
    std.debug.assert(apps.len > 0);

    var root = std.Io.Dir.cwd().openDir(io, apps, .{
        .iterate = true,
    }) catch |err| switch (err) {
        // A site with no pages of its own asks for nothing.
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer root.close(io);
    var walker = try root.walk(arena);
    defer walker.deinit();
    var seen: Set = .empty;
    var found: std.ArrayList(Operation) = .empty;
    var files: u32 = 0;

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or files == files_max) {
            continue;
        }

        const sort = site_fits.sort_of(entry.path) orelse continue;

        if (sort == .settings) {
            continue;
        }

        files += 1;

        const source = try root.readFileAlloc(io, entry.path, arena, .limited(file_bytes_max));
        const part: scan.Part = if (sort == .script) .script else .template;

        for (try scan.uses(arena, source, part)) |use| {
            if (use.kind != .operation or seen.contains(use.name)) {
                continue;
            }

            try seen.put(arena, use.name, {});
            try found.append(arena, .{
                .name = use.name,
                .where = try std.fmt.allocPrint(arena, "apps/{s}:{d}", .{ entry.path, use.line }),
            });
        }
    }

    return found.items;
}

/// The islands the site's pages place (`<Cart island />`, `dynamic`, `defer`), each by the key
/// it is loaded with (`template/compile.zig` `island_key`: the component's path in its app, its
/// top folder and ending left out); one placed with props adds a hash, matched by `reached_key`.
fn islands_of(io: std.Io, arena: std.mem.Allocator, apps: []const u8) ![]const []const u8 {
    std.debug.assert(apps.len > 0);

    var root = std.Io.Dir.cwd().openDir(io, apps, .{
        .iterate = true,
    }) catch |err| switch (err) {
        // A site with no pages of its own places no island.
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer root.close(io);
    var walker = try root.walk(arena);
    defer walker.deinit();
    var seen: Set = .empty;
    var files: u32 = 0;

    while (try walker.next(io)) |entry| {
        const page = std.mem.endsWith(u8, entry.path, ".publr");

        if (entry.kind != .file or !page or files == files_max) {
            continue;
        }

        files += 1;

        const source = try root.readFileAlloc(io, entry.path, arena, .limited(file_bytes_max));
        // `<app>/<folder…>`: where the file's imports are read from.
        const folder = std.fs.path.dirname(entry.path) orelse continue;
        var imports = std.mem.splitSequence(u8, source, "import ");

        _ = imports.next();

        while (imports.next()) |rest| {
            const name_end = std.mem.indexOfScalar(u8, rest, ' ') orelse continue;
            const name = rest[0..name_end];
            const quote_at = std.mem.indexOfAny(u8, rest, "'\"") orelse continue;
            const quote = rest[quote_at];
            const path_end = std.mem.indexOfScalarPos(u8, rest, quote_at + 1, quote) orelse
                continue;
            const path = rest[quote_at + 1 .. path_end];
            const component = name.len > 0 and std.ascii.isUpper(name[0]);

            if (!component or !std.mem.endsWith(u8, path, ".publr")) {
                continue;
            }

            if (!placed_as_island(source, name)) {
                continue;
            }

            const whole = try std.fs.path.resolvePosix(arena, &.{ folder, path });
            // `<app>/components/cart.dynamic.publr` → `cart`.
            const in_app = whole[(std.mem.indexOfScalar(u8, whole, '/') orelse continue) + 1 ..];
            const top_end = std.mem.indexOfScalar(u8, in_app, '/') orelse continue;
            const stem = @import("../template/compile.zig").stem_of(in_app)[top_end + 1 ..];

            try seen.put(arena, stem, {});
        }
    }

    return seen.keys();
}

/// Whether `source` places the component `name` as an island somewhere.
fn placed_as_island(source: []const u8, name: []const u8) bool {
    std.debug.assert(name.len > 0);

    var rest = source;

    while (std.mem.indexOf(u8, rest, name)) |at| {
        const opened = at > 0 and rest[at - 1] == '<';
        const after = rest[at + name.len ..];

        rest = after;

        if (!opened or after.len == 0 or std.ascii.isAlphanumeric(after[0])) {
            continue;
        }

        const tag = after[0 .. std.mem.indexOfScalar(u8, after, '>') orelse after.len];

        for ([_][]const u8{ " island", " dynamic", " defer" }) |word| {
            if (std.mem.indexOf(u8, tag, word)) |found| {
                const end = found + word.len;

                if (end == tag.len or (!std.ascii.isAlphanumeric(tag[end]) and tag[end] != '-')) {
                    return true;
                }
            }
        }
    }

    return false;
}

/// Whether the island `key` was loaded: as it is, or with the hash of its props after it.
fn reached_key(loaded: *const Set, key: []const u8) bool {
    if (loaded.contains(key)) {
        return true;
    }

    for (loaded.keys()) |one| {
        // `take_path` keeps only keys with a name.
        std.debug.assert(one.len > 0);

        if (one.len == key.len + 9 and std.mem.startsWith(u8, one, key) and one[key.len] == '-') {
            return true;
        }
    }

    return false;
}

test "an action and a batch of islands are read as what they reach" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var called: Set = .empty;
    var loaded: Set = .empty;

    try take_path(arena, "/shop/_actions/app.cart.add", &called, &loaded);
    try take_path(arena, "/_islands/?keys=bag-count,bag-panel", &called, &loaded);
    try take_path(arena, "/_islands/reviews-1a2b3c4d?x=1", &called, &loaded);

    try std.testing.expect(called.contains("cart.add"));
    try std.testing.expect(loaded.contains("bag-count") and loaded.contains("bag-panel"));
    try std.testing.expect(loaded.contains("reviews-1a2b3c4d"));
}

test "an island is what a page places with island, dynamic or defer" {
    const page = "<Base><Cart dynamic /><Note/><Promo island></Promo><Lazy defer-it /></Base>";

    try std.testing.expect(placed_as_island(page, "Cart"));
    try std.testing.expect(placed_as_island(page, "Promo"));
    try std.testing.expect(!placed_as_island(page, "Note"));
    try std.testing.expect(!placed_as_island(page, "Lazy"));
}
