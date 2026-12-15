//! Every page of the site on the release it runs and on the one it would move to, side by side
//! (`publr site check --pages`): each release serves a copy of its own, on this computer alone,
//! and a browser looks at both (`site_tests/compare.zig`). The copies hold the same content, so
//! what differs is the release's doing.
//!
//! A served copy must not reach anyone. Before either starts, the work that waited in it is
//! dropped (emails, webhooks, jobs, changes for later), with the keys it signs in elsewhere
//! with and whoever it trusts to sign people in; then it runs as a copy (`PUBLR_COPY`), offline
//! (`PUBLR_EGRESS=off`).

const std = @import("std");
const builtin = @import("builtin");
const db = @import("../../lib/db.zig");
const compare = @import("../../site_tests/compare.zig");

/// How long a release may take to start: it builds every page first.
const start_limit_ms: u32 = 5 * 60 * 1000;
const poll_ms: u32 = 100;

/// What a copy waits to do and what it could do it with, in the order it goes.
const emptied = [_][]const u8{
    "job_queue",
    "job_answers",
    "webhook_deliveries",
    "scheduled_changes",
    "background_work",
    "secrets",
    "connections",
    "sign_on_tokens",
    "sign_in_codes",
};

pub const Side = struct {
    binary: []const u8,
    database: [:0]const u8,
    /// Its project folder.
    folder: []const u8,
    /// What people call it: `Publr 0.10.1`.
    name: []const u8,
};

pub const Options = struct {
    pages: u32 = compare.pages_default,
    report: bool = false,
};

pub fn run(
    init: std.process.Init,
    before: Side,
    after: Side,
    /// Where the pictures go.
    results: []const u8,
    options: Options,
) !compare.Answer {
    std.debug.assert(!std.mem.eql(u8, before.database, after.database));

    const ports = try free_ports(init.io);
    var first: Serving = try .start(init, before, ports[0]);
    defer first.stop();
    var second: Serving = try .start(init, after, ports[1]);
    defer second.stop();

    try first.ready();
    try second.ready();

    // Quiet: it prints nothing of its own.
    var nowhere: std.Io.Writer.Discarding = .init(&.{});

    return compare.look(init, &nowhere.writer, .{
        .before = first.url,
        .after = second.url,
        .names = .{
            .before = before.name,
            .after = after.name,
        },
        .pages = options.pages,
        .report = options.report,
        .quiet = true,
        .results = results,
    });
}

/// The copy at `database` left with nothing to send and nothing to send it with.
fn silence(database: [:0]const u8) !void {
    std.debug.assert(database.len > 0);

    var runtime = try db.Runtime.init(.{});
    defer runtime.deinit();
    var connection = try db.Db.open(&runtime, database, .{
        .busy_timeout_ms = db.busy_timeout_ms,
    });
    defer connection.close();

    // An order's email keeps its key to the job that sends it: both go at once.
    try connection.exec("PRAGMA foreign_keys = OFF");

    inline for (emptied) |table| {
        if (try has(&connection, table)) {
            try connection.exec("DELETE FROM " ++ table);
        }
    }

    if (try has(&connection, "settings")) {
        try connection.exec("DELETE FROM settings WHERE key LIKE 'sign_on.%'");
    }
}

fn has(connection: *db.Db, table: []const u8) !bool {
    std.debug.assert(table.len > 0);

    var there = try connection.prepare(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1",
    );
    defer there.finalize();

    try there.bind_text(1, table);

    return there.step();
}

/// `P_PID`, the same on Linux and macOS.
const one_process: c_uint = 1;
/// `WEXITED`, the same on both too.
const only_ended: c_int = 4;
/// `WNOWAIT`: what it finds is still there to be waited for.
const only_look: c_int = if (builtin.os.tag == .linux) 0x0100_0000 else 0x20;

extern "c" fn waitid(kind: c_uint, id: c_uint, about: *std.c.siginfo_t, options: c_int) c_int;

pub const Serving = struct {
    init: std.process.Init,
    child: std.process.Child,
    url: []const u8,
    port: u16,
    name: []const u8,

    pub fn start(init: std.process.Init, side: Side, port: u16) !Serving {
        std.debug.assert(side.binary.len > 0);

        try silence(side.database);

        const arena = init.arena.allocator();
        const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{port});
        var environment = try init.environ_map.clone(arena);

        try environment.put("PUBLR_COPY", "check");
        try environment.put("PUBLR_EGRESS", "off");
        // Neither looks for a release of its own to move to.
        try environment.put("PUBLR_UPDATES", "managed");

        const child = try std.process.spawn(init.io, .{
            .argv = &.{
                side.binary,
                "--db",
                side.database,
                "serve",
                "--port",
                try std.fmt.allocPrint(arena, "{d}", .{port}),
                "--url",
                url,
            },
            .cwd = .{
                .path = side.folder,
            },
            .environ_map = &environment,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });

        return .{
            .init = init,
            .child = child,
            .url = url,
            .port = port,
            .name = side.name,
        };
    }

    /// Waits until it answers.
    pub fn ready(serving: *Serving) !void {
        std.debug.assert(serving.port > 0);

        const io = serving.init.io;
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", serving.port);
        var waited: u32 = 0;

        while (waited < start_limit_ms and !serving.ended()) : (waited += poll_ms) {
            if (address.connect(io, .{
                .mode = .stream,
            })) |stream| {
                stream.close(io);
                return;
            } else |err| {
                if (err != error.ConnectionRefused) {
                    return err;
                }
            }

            try io.sleep(.fromMilliseconds(poll_ms), .awake);
        }

        std.log.err("{s} did not start on a copy of the site{s}", .{
            serving.name,
            if (serving.ended()) ": it ended by itself" else "",
        });
        return error.DidNotStart;
    }

    /// Whether it stopped by itself: nothing will answer any more.
    fn ended(serving: *const Serving) bool {
        std.debug.assert(serving.port > 0);

        const pid = serving.child.id orelse return true;
        var about: std.c.siginfo_t = undefined;

        @memset(std.mem.asBytes(&about), 0);

        // Looked at, never taken: `stop` waits for it.
        const options = only_ended | std.c.W.NOHANG | only_look;

        const asked = waitid(one_process, @intCast(pid), &about, options);

        return asked == 0 and @backingInt(about.signo) != 0;
    }

    pub fn stop(serving: *Serving) void {
        std.debug.assert(serving.port > 0);

        serving.child.kill(serving.init.io);
        serving.* = undefined;
    }
};

/// Two ports nothing here listens on now; both held until both are known, so they differ.
pub fn free_ports(io: std.Io) ![2]u16 {
    const any = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var first = try any.listen(io, .{});
    defer first.deinit(io);
    var second = try any.listen(io, .{});
    defer second.deinit(io);

    const ports = [2]u16{
        first.socket.address.getPort(),
        second.socket.address.getPort(),
    };

    std.debug.assert(ports[0] > 0 and ports[0] != ports[1]);

    return ports;
}

test "the two ports are never the same" {
    for (0..20) |_| {
        const ports = try free_ports(std.testing.io);

        try std.testing.expect(ports[0] != ports[1]);
    }
}

test "a copy to be served has nothing waiting to leave it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    const dir = try scratch.dir.realPathFileAlloc(std.testing.io, ".", arena);
    const path = try std.fmt.allocPrintSentinel(arena, "{s}/publr.db", .{dir}, 0);

    {
        var runtime = try db.Runtime.init(.{});
        defer runtime.deinit();
        var connection = try db.Db.open(&runtime, path, .{});
        defer connection.close();

        try connection.exec("CREATE TABLE job_queue (id INTEGER)");
        try connection.exec("INSERT INTO job_queue VALUES (1), (2)");
        try connection.exec("CREATE TABLE settings (key TEXT, value TEXT)");
        try connection.exec("INSERT INTO settings VALUES ('sign_on.url', 'x'), ('title', 'Tea')");
    }

    try silence(path);

    var runtime = try db.Runtime.init(.{});
    defer runtime.deinit();
    var connection = try db.Db.open(&runtime, path, .{});
    defer connection.close();

    var left = try connection.prepare(
        "SELECT (SELECT count(*) FROM job_queue), (SELECT count(*) FROM settings)",
    );
    defer left.finalize();

    try std.testing.expect(try left.step());

    const counts = try left.read(struct {
        jobs: i64,
        settings: i64,
    }, arena);

    try std.testing.expectEqual(0, counts.jobs);
    try std.testing.expectEqual(1, counts.settings);
}
