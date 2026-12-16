//! What `publr test` runs against in a site's folder when no `--url` is named: a copy of the
//! site, made from its own database for this run and thrown away after. Tests buy, sign in and
//! send email; on the site itself that would reach real people. The copy reaches no one and
//! trusts no one the site trusted: the work waiting in it, its keys, its connections and its
//! sign-on are dropped before it starts, and it runs offline (`site_check/pages_compared.zig`).

const std = @import("std");
const gate = @import("gate.zig");
const site_check = @import("site_check.zig");
const pages_compared = @import("site_check/pages_compared.zig");
const version = @import("../publr/version.zig").version;

/// Copies of the site a project makes of itself: no test needs them.
const without = [_][]const u8{ "environments", "branches" };

pub const Copy = struct {
    init: std.process.Init,
    /// Where it lies, removed by `stop`.
    root: []const u8,
    serving: pages_compared.Serving,
    /// The copy's database, which the tests read and change through their helpers.
    database: [:0]const u8,
    /// Its project folder, as it is served.
    serving_folder: []const u8,

    /// The address the tests go to.
    pub fn url(copy: *const Copy) []const u8 {
        return copy.serving.url;
    }

    pub fn stop(copy: *Copy) void {
        std.debug.assert(copy.root.len > 0);

        const io = copy.init.io;
        const root = copy.root;

        copy.serving.stop();
        // Dropped error: said; a copy left behind holds nothing the site lacks.
        std.Io.Dir.cwd().deleteTree(io, root) catch |err| {
            std.log.warn("removing the test copy {s}: {t}", .{ root, err });
        };
    }
};

/// The site at `db_path` copied, and the copy served by this Publr until `stop`.
pub fn start(init: std.process.Init, db_path: [:0]const u8) !Copy {
    std.debug.assert(db_path.len > 0);

    const arena = init.arena.allocator();
    const io = init.io;
    var site = try gate.backup.Site.of(io, arena, db_path, null);

    site.without = &without;

    const root = try std.fmt.allocPrint(arena, "{s}/updates/test-{d}", .{
        site.data_dir,
        std.c.getpid(),
    });

    try std.Io.Dir.cwd().deleteTree(io, root);
    // Dropped error: said; the start's own error is the answer, and a copy left behind holds
    // nothing the site lacks.
    errdefer std.Io.Dir.cwd().deleteTree(io, root) catch |err| {
        std.log.warn("removing the test copy {s}: {t}", .{ root, err });
    };
    try site_check.copy_site(site, arena, db_path, root);

    const binary = try std.process.executablePathAlloc(io, arena);
    const ports = try pages_compared.free_ports(io);
    const database = try std.fs.path.joinZ(arena, &.{ root, "data", site.database });
    const folder = try site_check.folder_of(arena, io, root);
    var serving: pages_compared.Serving = try .start(init, .{
        .binary = binary,
        .database = database,
        .folder = folder,
        .name = "Publr " ++ version,
        .copy = @import("project.zig").test_copy_name,
    }, ports[0]);
    errdefer serving.stop();

    try serving.ready();

    return .{
        .init = init,
        .root = root,
        .database = database,
        .serving_folder = folder,
        .serving = serving,
    };
}

const Helpers = @import("test_copy_helpers.zig").Helpers;

pub fn helpers_of(copy: *const Copy) Helpers {
    std.debug.assert(copy.database.len > 0);

    return .{
        .io = copy.init.io,
        .gpa = copy.init.gpa,
        .keep = copy.init.arena.allocator(),
        .database = copy.database,
        .folder = copy.serving_folder,
    };
}

/// What a test asks of the copy (`site_tests.Site`), answered by `helpers`.
pub fn answer(context: *anyopaque, arena: std.mem.Allocator, said: []const u8) anyerror![]const u8 {
    const helpers: *Helpers = @ptrCast(@alignCast(context));

    return helpers.answer(arena, said);
}
