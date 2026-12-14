const std = @import("std");
const db = @import("../lib/db.zig");
const hold = @import("../lib/hold.zig");
const report = @import("../lib/report.zig");
const gate = @import("gate.zig");
const operator = @import("operator.zig");

const version = @import("../publr/version.zig").version;

pub const help =
    \\  db check                What this release would find opening the database: the
    \\                          release that last opened it, migrations to run, and every
    \\                          way its shape differs; exits 1 when the gate would refuse it
    \\  db conform [--dry-run]  Bring a database this release refuses only for its shape (one
    \\                          a development build made) to this release's shape: tables
    \\                          rebuilt, refused indexes dropped, what has no place written to
    \\                          left-out.json in the backup taken first; --dry-run only lists it
    \\  db tables               Every table, its rows, and whether it is core's
    \\  db verify               Whether the database file is whole: every page and index
    \\                          read, every reference followed; exits 1 when it is damaged
    \\  db draft <schema.sql>   The next migration, drafted from what this build's schema
    \\                          adds to that one (the last release's)
    \\  backups                 The backups taken before each update, newest first
    \\  restore <name>          Put the site back as a backup holds it (stop `serve` first)
    \\
;

/// `publr db check`, `publr backups`, `publr restore <name>`: the commands that look at the
/// database and its backups without going through the gate, so they work on a database the
/// gate refuses.
pub fn run(
    init: std.process.Init,
    out: *std.Io.Writer,
    db_path: [:0]const u8,
    args: []const []const u8,
) !u8 {
    std.debug.assert(args.len > 0);
    std.debug.assert(db_path.len > 0);

    const arena = init.arena.allocator();
    const command = args[0];
    const writes = std.mem.eql(u8, command, "restore") or
        (args.len > 1 and std.mem.eql(u8, args[1], "conform"));
    // These write past the server: a held site is waited for, and not held meanwhile.
    var latch: ?hold.Latch = if (writes and @import("../server.zig").exists(init.io, db_path))
        try .begun(init.io, db_path)
    else
        null;
    defer if (latch) |*entered| entered.close();

    if (std.mem.eql(u8, command, "db") and args.len == 2 and std.mem.eql(u8, args[1], "check")) {
        return check(init, out, db_path);
    }

    if (std.mem.eql(u8, command, "db") and args.len >= 2 and std.mem.eql(u8, args[1], "conform")) {
        const dry_run = args.len == 3 and std.mem.eql(u8, args[2], "--dry-run");

        if (args.len == 2 or dry_run) {
            return @import("database/conform.zig").run(init, out, db_path, dry_run);
        }
    }

    if (std.mem.eql(u8, command, "db") and args.len == 2 and std.mem.eql(u8, args[1], "tables")) {
        return tables(init, out, db_path);
    }

    if (std.mem.eql(u8, command, "db") and args.len == 2 and std.mem.eql(u8, args[1], "verify")) {
        return verify(init, out, db_path);
    }

    if (std.mem.eql(u8, command, "db") and args.len == 3 and std.mem.eql(u8, args[1], "draft")) {
        return draft(init, out, args[2]);
    }

    if (std.mem.eql(u8, command, "backups") and args.len == 1) {
        return list(init, out, db_path);
    }

    if (std.mem.eql(u8, command, "restore") and args.len == 2) {
        return restore(init, out, db_path, args[1]);
    }

    try out.print("publr {s}: unknown arguments\n\n{s}", .{
        try std.mem.join(arena, " ", args),
        help,
    });

    return 2;
}

/// Whether `args` is one of these commands.
pub fn handles(args: []const []const u8) bool {
    std.debug.assert(args.len > 0);

    return std.mem.eql(u8, args[0], "db") or std.mem.eql(u8, args[0], "backups") or
        std.mem.eql(u8, args[0], "restore");
}

fn check(init: std.process.Init, out: *std.Io.Writer, db_path: [:0]const u8) !u8 {
    std.debug.assert(db_path.len > 0);
    std.debug.assert(version.len > 0);

    const arena = init.arena.allocator();
    var runtime = try db.Runtime.init(.{});
    defer runtime.deinit();
    var connection = try db.open(&runtime, db_path);
    defer connection.close();

    const status = try gate.status(&connection, &runtime, arena);

    try out.print("database   {s}\nlast opened by {s}; this is {s}\n", .{
        db_path,
        status.release orelse "no recorded release (made before 0.3.0)",
        version,
    });

    for (status.plan.pending) |migration| {
        try out.print("to run     {s} {s}{s}\n", .{
            migration.source,
            migration.name,
            if (migration.one_way) " (one-way)" else "",
        });
    }

    for (status.plan.unknown) |row| {
        try out.print("newer      {s} {s}{s}: a newer release ran it\n", .{
            row.source,
            row.name,
            if (row.one_way) " (one-way)" else "",
        });
    }

    for (status.differences) |difference| {
        try out.print("{s} {s}: expects {s}, has {s}\n", .{
            if (difference.compatible) "fine      " else "refused   ",
            difference.subject,
            difference.expected,
            difference.live,
        });
    }

    if (status.failure) |failure| {
        try out.print("refused    migrations: run on a copy, they failed with {s}\n", .{failure});
    }

    const refused = status.refused();

    try out.print("{s}\n", .{if (refused)
        "This release would refuse it."
    else
        "This release would open it."});

    return @intFromBool(refused);
}

fn tables(init: std.process.Init, out: *std.Io.Writer, db_path: [:0]const u8) !u8 {
    std.debug.assert(db_path.len > 0);

    const arena = init.arena.allocator();
    var runtime = try db.Runtime.init(.{});
    defer runtime.deinit();
    var connection = try db.open(&runtime, db_path);
    defer connection.close();

    for ((try db.shape.read(&connection, arena)).tables) |table| {
        // The name is one SQLite reported, never data from outside.
        const sql = try std.fmt.allocPrint(arena, "SELECT count(*) FROM \"{s}\"", .{table.name});
        var count = try connection.prepare_dynamic(sql);
        defer count.finalize();

        _ = try count.step();
        try out.print("{s} {d} {s}\n", .{ table.name, count.read_int(), owner_of(table.name) });
    }

    return 0;
}

/// `publr db verify`: the file read whole, as a copy of it must be before it counts as a
/// backup. A page that does not read, an index that disagrees with its table or a row that
/// refers to a missing one is named, and the answer is 1.
fn verify(init: std.process.Init, out: *std.Io.Writer, db_path: [:0]const u8) !u8 {
    std.debug.assert(db_path.len > 0);
    std.debug.assert(db_path.len <= std.fs.max_path_bytes);

    const arena = init.arena.allocator();
    var runtime = try db.Runtime.init(.{});
    defer runtime.deinit();
    var connection = try db.open(&runtime, db_path);
    defer connection.close();

    const Verdict = struct {
        text: []const u8,
    };
    var whole = try connection.prepare("PRAGMA integrity_check");
    defer whole.finalize();

    if (try whole.step()) {
        const verdict = try whole.read(Verdict, arena);

        if (!std.mem.eql(u8, verdict.text, "ok")) {
            try out.print("damaged: {s}\n", .{verdict.text});

            return 1;
        }
    }

    var references = try connection.prepare("PRAGMA foreign_key_check");
    defer references.finalize();

    if (try references.step()) {
        try out.writeAll("damaged: a row refers to a missing one\n");

        return 1;
    }

    // A file with nothing in it reads without complaint, and holds no site.
    if ((try db.shape.read(&connection, arena)).tables.len == 0) {
        try out.writeAll("damaged: it holds no tables\n");

        return 1;
    }

    try out.writeAll("whole\n");

    return 0;
}

/// `core` for a table `schema.sql` makes, `other` for a plugin's or an index's own.
fn owner_of(table: []const u8) []const u8 {
    std.debug.assert(table.len > 0);

    for (db.schema.tables) |core| {
        if (std.mem.eql(u8, core, table)) {
            return "core";
        }
    }

    return "other";
}

/// `publr db draft <schema.sql of the last release>`: the next migration's start.
fn draft(init: std.process.Init, out: *std.Io.Writer, released_path: []const u8) !u8 {
    std.debug.assert(released_path.len > 0);

    const arena = init.arena.allocator();
    const limit: std.Io.Limit = .limited(16 << 20);
    const released = try std.Io.Dir.cwd().readFileAllocOptions(
        init.io,
        released_path,
        arena,
        limit,
        .of(u8),
        0,
    );
    var runtime = try db.Runtime.init(.{});
    defer runtime.deinit();

    try @import("database/draft.zig").write(&runtime, arena, released, out);

    return 0;
}

fn list(init: std.process.Init, out: *std.Io.Writer, db_path: [:0]const u8) !u8 {
    std.debug.assert(db_path.len > 0);

    const arena = init.arena.allocator();
    const site = try gate.backup.Site.of(init.io, arena, db_path, null);
    const entries = try gate.backup.list(site, arena);

    if (entries.len == 0) {
        try out.print("No backups yet. One is taken before each update.\n", .{});
        return 0;
    }

    for (entries) |entry| {
        try out.print("{s}  {s} -> {s}\n", .{
            entry.name,
            if (entry.about.from.len == 0) "(new)" else entry.about.from,
            entry.about.to,
        });
    }

    return 0;
}

/// The site as it is now, backed up before a restore replaces it: a restore loses what was
/// written since the backup, so that is kept too.
fn keep_current(init: std.process.Init, site: gate.backup.Site, db_path: [:0]const u8) !void {
    std.debug.assert(db_path.len > 0);
    std.debug.assert(site.database.len > 0);

    const arena = init.arena.allocator();
    var runtime = try db.Runtime.init(.{});
    defer runtime.deinit();
    var connection = try db.open(&runtime, db_path);
    defer connection.close();

    const has_settings = try db.schema.has_table(&connection, "settings");
    const release = if (has_settings)
        try @import("../store/settings.zig").get(&connection, arena, gate.release_key)
    else
        null;
    const made = try gate.backup.make(site, &connection, arena, .{
        .from = release orelse "",
        .to = "restore",
        .at_ms = @import("../sdk.zig").context.wall_clock_ms(init.io),
        .database = site.database,
    }, .{
        .prune = false,
    });

    report.info("publr restore: kept the site as it was in {s}\n", .{made});
}

fn restore(
    init: std.process.Init,
    out: *std.Io.Writer,
    db_path: [:0]const u8,
    name: []const u8,
) !u8 {
    std.debug.assert(db_path.len > 0);
    std.debug.assert(name.len > 0);

    const arena = init.arena.allocator();

    if (try operator.find(init.io, arena, db_path)) |running| {
        report.err("publr restore: a server runs for {s} on port {d}; stop it first", .{
            db_path,
            running.port,
        });
        return 1;
    }

    const site = try gate.backup.Site.of(init.io, arena, db_path, null);

    for (try gate.backup.list(site, arena)) |entry| {
        if (std.mem.eql(u8, entry.name, name)) {
            try keep_current(init, site, db_path);
            try gate.backup.restore(site, arena, entry);
            try out.print("Restored {s}: the site as it was before {s} opened it.\n", .{
                entry.name,
                entry.about.to,
            });
            return 0;
        }
    }

    report.err("publr restore: no backup named {s}; `publr backups` lists them", .{name});

    return 1;
}
