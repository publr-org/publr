//! `publr hold --for <seconds>`: the site written to by nobody for a short while, its pages
//! going on, so its data can be copied and tried elsewhere and, if it moves there, nothing
//! saved is left behind. This process is the holder: it keeps the database's write lock, and
//! that of every copy the site keeps (environments, branches), until it is told to let go, the
//! time given runs out, or it ends for any reason. Whoever started it talks to it in lines:
//! it says `held` once nothing is being written any more, then answers `still` and `let go`.
//! What it answers at the end is the point of it: `unbroken` means that between `held` and
//! then not one write landed, so a copy taken in between is the latest there is.
const std = @import("std");
const db = @import("../lib/db.zig");
const holding_module = @import("../lib/hold.zig");
const report = @import("../lib/report.zig");
const server = @import("../server.zig");
const place = @import("branches/place.zig");

pub const command = "hold";
const wait_default_s: u32 = 10;
/// The longest people's requests may be kept out while those under way end: it is quick work,
/// and what does not end by then is not waited for.
const shut_wait_ms: i64 = 5_000;
/// How often the time left is looked at while nobody says anything.
const look_ms: i32 = 200;
const line_bytes_max: u32 = 64;

const help =
    \\Usage: publr [--db <path>] hold --for <seconds> [--wait <seconds>]
    \\
    \\Holds the site and the copies it keeps: their pages are served, and every write is
    \\answered 503 with Publr-Held: 1 and Retry-After, or waits, until the hold is over.
    \\Queued work under way is waited for first, while people go on saving.
    \\
    \\  --for <seconds>   The longest it is held, up to 600; it ends by itself then
    \\  --wait <seconds>  The longest to wait for queued work under way (default 10): people
    \\                    go on saving meanwhile. Not ended by then, nothing is held
    \\
    \\Says `held` once nothing is being written, or `not held` when something went on being
    \\written. Then, a line at a time on standard input:
    \\  still             answered `held <milliseconds left>`
    \\  let go            ends the hold, answered `unbroken`
    \\The end of the input ends it too. `over` when its time ran out before: what was written
    \\since is not in a copy taken while it was held. Ends with 0 only after `unbroken`.
    \\
;

const Flags = struct {
    for_s: u32,
    wait_s: u32 = wait_default_s,
};

pub fn run(
    init: std.process.Init,
    out: *std.Io.Writer,
    db_path: [:0]const u8,
    args: []const []const u8,
) !u8 {
    std.debug.assert(db_path.len > 0);

    const flags = flags_of(args) orelse {
        try out.writeAll(help);
        return 2;
    };

    if (!server.exists(init.io, db_path)) {
        report.err("publr hold: there is no site at {s}", .{db_path});
        return 1;
    }

    var runtime = try db.Runtime.init(.{});
    defer runtime.deinit();

    var holder: Holder = .{
        .io = init.io,
        .arena = init.arena.allocator(),
        .runtime = &runtime,
    };
    defer holder.let_go();

    holder.hold(db_path, flags.wait_s) catch |err| {
        report.err("publr hold: not held: {s}: {s}", .{ holder.busy, reason_of(err) });
        try say(out, "not held\n", .{});
        return 1;
    };

    const limit: holding_module.Limit = .begin(init.io, flags.for_s);

    try say(out, "held\n", .{});

    const unbroken = try listen(init.io, out, limit);

    holder.let_go();
    try say(out, "{s}\n", .{if (unbroken) "unbroken" else "over"});

    return if (unbroken) 0 else 3;
}

fn reason_of(err: anyerror) []const u8 {
    std.debug.assert(@errorName(err).len > 0);

    return switch (err) {
        error.StillWriting => "something was still being written, or it is held already",
        error.Busy => "something kept the database",
        else => @errorName(err),
    };
}

fn say(out: *std.Io.Writer, comptime format: []const u8, args: anytype) !void {
    comptime std.debug.assert(std.mem.endsWith(u8, format, "\n"));

    try out.print(format, args);
    try out.flush();
}

fn flags_of(args: []const []const u8) ?Flags {
    std.debug.assert(args.len <= 128);

    var flags: Flags = .{
        .for_s = 0,
    };
    var index: u32 = 0;

    while (index + 1 < args.len) : (index += 2) {
        // Dropped error: what does not read is answered with the command's help.
        const seconds = std.fmt.parseInt(u32, args[index + 1], 10) catch return null;

        if (std.mem.eql(u8, args[index], "--for")) {
            flags.for_s = seconds;
        } else if (std.mem.eql(u8, args[index], "--wait")) {
            flags.wait_s = seconds;
        } else {
            return null;
        }
    }

    const fits = flags.for_s > 0 and flags.for_s <= holding_module.seconds_max and
        flags.wait_s <= holding_module.seconds_max;

    return if (index == args.len and fits) flags else null;
}

/// Every database of the site, held together.
const Holder = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    runtime: *db.Runtime,
    held: std.ArrayList(*Held) = .empty,
    /// The database being taken, for saying which one could not be.
    busy: []const u8 = "",

    const Held = struct {
        db_path: [:0]const u8,
        doors: holding_module.Doors,
        connection: ?db.Db = null,
        transaction: ?db.Transaction = null,
    };

    /// The site's own database first: once it is held no copy is made, so those found then are
    /// all there are.
    fn hold(holder: *Holder, db_path: [:0]const u8, wait_s: u32) !void {
        std.debug.assert(holder.held.items.len == 0);

        const wait_ms = @as(i64, wait_s) * std.time.ms_per_s;
        const until_ms = holding_module.awake_ms(holder.io) + wait_ms;

        try holder.quiet(db_path, until_ms);
        try holder.quiet_copies(db_path, until_ms);

        const shut_ms = holding_module.awake_ms(holder.io) + shut_wait_ms;

        try holder.shut(holder.held.items[0], shut_ms);
        try holder.quiet_copies(db_path, shut_ms);

        for (holder.held.items[1..]) |copy| {
            try holder.shut(copy, shut_ms);
        }
    }

    fn quiet(holder: *Holder, db_path: [:0]const u8, until_ms: i64) !void {
        std.debug.assert(!holder.has(db_path));

        holder.busy = db_path;

        const one = try holder.arena.create(Held);

        one.* = .{
            .db_path = db_path,
            .doors = try .open(holder.io, db_path),
        };
        holder.held.append(holder.arena, one) catch |err| {
            one.doors.close();
            return err;
        };

        if (!try one.doors.quiet(until_ms)) {
            return error.StillWriting;
        }
    }

    /// The copies not taken yet: environments and branches, each in a folder of its own.
    fn quiet_copies(holder: *Holder, db_path: []const u8, until_ms: i64) !void {
        std.debug.assert(holder.has(db_path));

        const data = std.fs.path.dirname(db_path) orelse ".";

        for (std.enums.values(place.Kind)) |kind| {
            for (try place.list(holder.io, holder.arena, data, kind)) |name| {
                const folder = try place.folder(holder.arena, data, kind, name);
                const path = try std.fs.path.joinZ(holder.arena, &.{ folder, place.db_path });

                if (!holder.has(path)) {
                    try holder.quiet(path, until_ms);
                }
            }
        }
    }

    fn has(holder: *const Holder, db_path: []const u8) bool {
        std.debug.assert(db_path.len > 0);

        for (holder.held.items) |one| {
            if (std.mem.eql(u8, one.db_path, db_path)) {
                return true;
            }
        }

        return false;
    }

    /// Requests kept out and the database's own write lock taken, which stops whatever does
    /// not go through the latch.
    fn shut(holder: *Holder, one: *Held, until_ms: i64) !void {
        std.debug.assert(one.transaction == null);

        holder.busy = one.db_path;

        if (!try one.doors.shut(until_ms)) {
            return error.StillWriting;
        }

        const left_ms = @max(until_ms - holding_module.awake_ms(holder.io), 100);

        one.connection = try db.Db.open(holder.runtime, one.db_path, .{
            .busy_timeout_ms = @intCast(@min(left_ms, db.busy_timeout_ms)),
        });
        one.transaction = try one.connection.?.transaction();

        std.debug.assert(one.connection.?.transaction_depth == 1);
    }

    /// Everything given back; again changes nothing.
    fn let_go(holder: *Holder) void {
        for (holder.held.items) |one| {
            if (one.transaction) |*transaction| {
                transaction.rollback();
            }

            if (one.connection) |*connection| {
                connection.close();
            }

            one.doors.close();
        }

        holder.held.clearRetainingCapacity();

        std.debug.assert(holder.runtime.open_count == 0);
    }
};

/// What whoever asked says, until it lets go (true) or the time is over (false).
fn listen(io: std.Io, out: *std.Io.Writer, limit: holding_module.Limit) !bool {
    std.debug.assert(limit.allowed_ms > 0);

    var buffer: [line_bytes_max]u8 = undefined;
    var length: usize = 0;

    while (true) {
        const left_ms = limit.left_ms(io);

        if (left_ms == 0) {
            return false;
        }

        var waiting = [_]std.posix.pollfd{.{
            .fd = std.posix.STDIN_FILENO,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};

        if (try std.posix.poll(&waiting, @intCast(@min(left_ms, look_ms))) == 0) {
            continue;
        }

        // Dropped error: an input that cannot be read has ended, and with it the hold.
        const read = std.posix.read(std.posix.STDIN_FILENO, buffer[length..]) catch 0;

        // Looked at again: the machine may have slept while this waited.
        if (limit.left_ms(io) == 0) {
            return false;
        }

        if (read == 0) {
            return true;
        }

        length += read;

        while (std.mem.indexOfScalar(u8, buffer[0..length], '\n')) |end| {
            const line = std.mem.trim(u8, buffer[0..end], " \r");

            if (std.mem.eql(u8, line, "let go")) {
                return true;
            }

            if (std.mem.eql(u8, line, "still")) {
                try say(out, "held {d}\n", .{limit.left_ms(io)});
            }

            std.mem.copyForwards(u8, &buffer, buffer[end + 1 .. length]);
            length -= end + 1;
        }

        // A line longer than any there is: said again from its end.
        if (length == buffer.len) {
            length = 0;
        }
    }
}

test "what the hold command takes" {
    const testing = std.testing;

    try testing.expectEqual(@as(u32, 30), flags_of(&.{ "--for", "30" }).?.for_s);
    try testing.expectEqual(wait_default_s, flags_of(&.{ "--for", "30" }).?.wait_s);
    try testing.expectEqual(@as(u32, 2), flags_of(&.{ "--wait", "2", "--for", "30" }).?.wait_s);
    try testing.expect(flags_of(&.{}) == null);
    try testing.expect(flags_of(&.{"--for"}) == null);
    try testing.expect(flags_of(&.{ "--for", "0" }) == null);
    try testing.expect(flags_of(&.{ "--for", "601" }) == null);
    try testing.expect(flags_of(&.{ "--for", "soon" }) == null);
    try testing.expect(flags_of(&.{ "--until", "30" }) == null);
}

test "a site is held with its copies, each closed to writes, and all let go together" {
    const testing = std.testing;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scratch = testing.tmpDir(.{});
    defer scratch.cleanup();
    const folder = try scratch.dir.realPathFileAlloc(io, ".", arena);

    try scratch.dir.createDirPath(io, "data/branches/blue/data");
    try scratch.dir.createDirPath(io, "data/environments/staging/data");

    var runtime = try db.Runtime.init(.{});
    defer runtime.deinit();

    const paths = [_][]const u8{
        "data/publr.db",
        "data/branches/blue/data/publr.db",
        "data/environments/staging/data/publr.db",
    };
    var sites: [paths.len]db.Db = undefined;

    for (paths, &sites) |path, *site| {
        site.* = try db.Db.open(&runtime, try std.fs.path.joinZ(arena, &.{ folder, path }), .{});
        try site.exec("CREATE TABLE notes (text TEXT)");
    }

    defer for (&sites) |*site| site.close();

    // The holder is a process of its own; here only its state is.
    var holding: db.Runtime = .{
        .heap = null,
    };
    var holder: Holder = .{
        .io = io,
        .arena = arena,
        .runtime = &holding,
    };

    try holder.hold(try std.fs.path.joinZ(arena, &.{ folder, paths[0] }), 1);
    try testing.expectEqual(paths.len, holder.held.items.len);

    for (&sites) |*site| {
        try testing.expectError(error.Busy, site.exec("INSERT INTO notes VALUES ('lost')"));
    }

    holder.let_go();

    for (&sites) |*site| {
        try site.exec("INSERT INTO notes VALUES ('saved')");
    }
}
