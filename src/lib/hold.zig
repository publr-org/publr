//! Holding a site: for a short while nothing is written to it, by any process, while its
//! pages go on being served. One process, the holder (`publr hold`), keeps the database's own
//! write lock; every process that writes also goes through a latch, four empty files beside
//! the database that are only ever locked, never read. A lock goes with the process that has
//! it, so a holder that ends, however it ends, leaves nothing held.
//!
//! The database's lock alone would stop every write too, but whoever met it would wait there
//! for seconds, and `serve` answers one request at a time. With the latch a process knows
//! before it begins a piece of work, and the holder never takes the lock in the middle of one:
//! what has begun ends first. Queued work, which may take long, is waited for while people go
//! on saving (`asked`, `background`); requests, which are quick, only then (`closing`,
//! `requests`).
const std = @import("std");

/// A piece of work that may write: a request, or what runs beside them and may take long (a
/// job, pages built ahead, a command).
pub const Work = enum { request, background };

/// The longest a site may be held, whatever the holder was told.
pub const seconds_max: u32 = 600;
/// The files' folder is named as the database with this after it.
const folder_suffix = ".hold";
const step_ms: i64 = 5;

/// What each file's lock says. The holder's is exclusive, everyone else's shared.
const Lock = enum {
    /// The site is to be held: no background work begins.
    asked,
    /// Background work under way.
    background,
    /// Nothing that writes begins.
    closing,
    /// Requests under way.
    requests,
};

pub const Error = error{
    /// The site is held, or about to be, for longer than was waited.
    Held,
    /// The files could not be made or opened.
    Unavailable,
    /// The filesystem locks no files, so no site on it can be held.
    Unsupported,
} || std.Io.Cancelable;

/// The four files, opened once by each process that writes.
const Files = struct {
    io: std.Io,
    files: [locks_count]std.Io.File,

    const locks_count = @typeInfo(Lock).@"enum".field_names.len;

    fn open(io: std.Io, db_path: []const u8) Error!Files {
        std.debug.assert(db_path.len > 0);

        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        // Dropped error: no path is longer, so it cannot be opened.
        const path = std.fmt.bufPrint(&path_buffer, "{s}{s}", .{ db_path, folder_suffix }) catch
            return error.Unavailable;
        var folder = std.Io.Dir.cwd().createDirPathOpen(io, path, .{}) catch |err| {
            return unavailable(path, err);
        };
        defer folder.close(io);

        var opened: Files = .{
            .io = io,
            .files = undefined,
        };
        var count: u32 = 0;
        errdefer for (opened.files[0..count]) |file| file.close(io);

        for (std.enums.values(Lock), &opened.files) |lock, *file| {
            file.* = folder.createFile(io, @tagName(lock), .{
                .truncate = false,
            }) catch |err| return unavailable(path, err);
            count += 1;
        }

        std.debug.assert(count == locks_count);

        if (opened.of(.asked).tryLock(io, .shared)) |free_now| {
            if (free_now) {
                opened.give(.asked);
            }
        } else |err| switch (err) {
            error.FileLocksUnsupported => return error.Unsupported,
            else => return unavailable(path, err),
        }

        return opened;
    }

    fn unavailable(path: []const u8, err: anyerror) Error {
        std.log.err("{s}: {t}", .{ path, err });

        return if (err == error.Canceled) error.Canceled else error.Unavailable;
    }

    fn close(opened: *Files) void {
        for (opened.files) |file| {
            file.close(opened.io);
        }

        opened.* = undefined;
    }

    fn of(opened: *const Files, lock: Lock) std.Io.File {
        return opened.files[@backingInt(lock)];
    }

    /// Whether the lock was free, and is this process's now. One that could not be asked for
    /// reads as taken: nothing is written on a guess.
    fn take(opened: *const Files, lock: Lock, kind: std.Io.File.Lock) bool {
        std.debug.assert(kind != .none);

        // Dropped error: said, and answered as taken, which refuses the write.
        return opened.of(lock).tryLock(opened.io, kind) catch |err| {
            std.log.err("hold: {t} could not be asked for: {t}", .{ lock, err });

            return false;
        };
    }

    fn give(opened: *const Files, lock: Lock) void {
        opened.of(lock).unlock(opened.io);
    }

    /// Whether nobody has it exclusively.
    fn free(opened: *const Files, lock: Lock) bool {
        std.debug.assert(lock == .asked or lock == .closing);

        if (!opened.take(lock, .shared)) {
            return false;
        }

        opened.give(lock);

        return true;
    }
};

/// What a process that writes goes through: entered before each piece of work, left after it.
pub const Latch = struct {
    files: Files,
    within: ?Work = null,

    pub fn open(io: std.Io, db_path: []const u8) Error!Latch {
        std.debug.assert(db_path.len > 0);

        return .{
            .files = try .open(io, db_path),
        };
    }

    /// Opened and gone through at once, as work beside the requests: for a process that writes
    /// from its start, until it leaves or closes it. A site held now is waited for. Null where
    /// no site can be held.
    pub fn begun(io: std.Io, db_path: []const u8) Error!?Latch {
        std.debug.assert(db_path.len > 0);

        var latch = Latch.open(io, db_path) catch |err| {
            return if (err == error.Unsupported) null else err;
        };
        errdefer latch.close();

        try latch.enter_waiting(.background);

        return latch;
    }

    pub fn close(latch: *Latch) void {
        latch.files.close();
        latch.* = undefined;
    }

    /// Begins a piece of work, unless the site is held or about to be: then false, at once,
    /// and nothing may be written.
    pub fn enter(latch: *Latch, work: Work) bool {
        std.debug.assert(latch.within == null);

        const announced: Lock, const under_way: Lock = locks_of(work);

        // The announcement is looked at first so that a holder waiting for the work under way
        // is never kept waiting by work beginning after it.
        if (!latch.files.free(announced) or !latch.files.take(under_way, .shared)) {
            return false;
        }

        latch.within = work;

        return true;
    }

    pub fn leave(latch: *Latch) void {
        std.debug.assert(latch.within != null);

        latch.files.give(locks_of(latch.within.?)[1]);
        latch.within = null;
    }

    /// `enter` for what has nobody waiting on it: while the site is held it waits, for as
    /// long as a site may be.
    pub fn enter_waiting(latch: *Latch, work: Work) Error!void {
        std.debug.assert(latch.within == null);

        const io = latch.files.io;
        const begun_ms = awake_ms(io);
        var said = false;

        while (!latch.enter(work)) {
            if (awake_ms(io) - begun_ms > (seconds_max + 60) * std.time.ms_per_s) {
                return error.Held;
            }

            if (!said) {
                said = true;
                std.log.info("the site is held while it is moved; going on once it is let go", .{});
            }

            try io.sleep(.fromMilliseconds(step_ms * 10), .awake);
        }
    }

    /// Whether someone is about to hold the site: work that comes in pieces ends after the
    /// one under way.
    pub fn asked(latch: *const Latch) bool {
        return !latch.files.free(.asked);
    }
};

/// What says none of `work` begins any more, and what says some is under way.
const Pair = struct {
    Lock,
    Lock,
};

fn locks_of(work: Work) Pair {
    return switch (work) {
        .request => .{ .closing, .requests },
        .background => .{ .asked, .background },
    };
}

/// Whether the site whose database is at `db_path` is held or about to be, for a process that
/// is not one of its own.
pub fn is_held(io: std.Io, db_path: []const u8) Error!bool {
    std.debug.assert(db_path.len > 0);

    var files: Files = try .open(io, db_path);
    defer files.close();

    return !files.free(.asked) or !files.free(.closing);
}

/// The holder's side: nothing that writes begins once both are taken, and none is under way.
pub const Doors = struct {
    files: Files,

    pub fn open(io: std.Io, db_path: []const u8) Error!Doors {
        return .{
            .files = try .open(io, db_path),
        };
    }

    /// Every lock is given back with its file.
    pub fn close(doors: *Doors) void {
        doors.files.close();
        doors.* = undefined;
    }

    /// No background work begins any more, and what was under way has ended; requests go on.
    /// False when it had not by `until_ms` (`awake_ms`), or someone else holds the site.
    pub fn quiet(doors: *const Doors, until_ms: i64) std.Io.Cancelable!bool {
        return try doors.wait(.asked, until_ms) and try doors.wait(.background, until_ms);
    }

    /// Nothing that writes begins any more, and nothing is under way.
    pub fn shut(doors: *const Doors, until_ms: i64) std.Io.Cancelable!bool {
        return try doors.wait(.closing, until_ms) and try doors.wait(.requests, until_ms);
    }

    fn wait(doors: *const Doors, lock: Lock, until_ms: i64) std.Io.Cancelable!bool {
        std.debug.assert(until_ms >= 0);

        const io = doors.files.io;

        while (!doors.files.take(lock, .exclusive)) {
            if (awake_ms(io) >= until_ms) {
                return false;
            }

            try io.sleep(.fromMilliseconds(1), .awake);
        }

        return true;
    }
};

pub fn awake_ms(io: std.Io) i64 {
    return std.Io.Clock.awake.now(io).toMilliseconds();
}

/// How long a hold may last. Both clocks count: the one that only goes forward, and the time
/// of day, which a machine woken from a snapshot is told again while the other one stood still.
pub const Limit = struct {
    allowed_ms: i64,
    boot_ms: i64,
    real_ms: i64,

    pub fn begin(io: std.Io, seconds: u32) Limit {
        std.debug.assert(seconds > 0 and seconds <= seconds_max);

        return .{
            .allowed_ms = @as(i64, seconds) * std.time.ms_per_s,
            .boot_ms = std.Io.Clock.boot.now(io).toMilliseconds(),
            .real_ms = std.Io.Clock.real.now(io).toMilliseconds(),
        };
    }

    /// What is left of it; 0 once it is over.
    pub fn left_ms(limit: Limit, io: std.Io) i64 {
        return limit.left_at(
            std.Io.Clock.boot.now(io).toMilliseconds(),
            std.Io.Clock.real.now(io).toMilliseconds(),
        );
    }

    /// A time of day set back counts for nothing: the other clock still ends the hold.
    fn left_at(limit: Limit, boot_ms: i64, real_ms: i64) i64 {
        std.debug.assert(limit.allowed_ms > 0);

        const passed_ms = @max(boot_ms - limit.boot_ms, real_ms - limit.real_ms, 0);

        return @max(limit.allowed_ms - passed_ms, 0);
    }
};

const testing = std.testing;

const Site = struct {
    scratch: std.testing.TmpDir,
    db_path: []const u8,

    fn init(site: *Site) !void {
        std.debug.assert(folder_suffix.len > 0);

        site.scratch = testing.tmpDir(.{});

        const folder = try site.scratch.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(folder);

        site.db_path = try std.fs.path.join(testing.allocator, &.{ folder, "publr.db" });
    }

    fn deinit(site: *Site) void {
        testing.allocator.free(site.db_path);
        site.scratch.cleanup();
    }
};

test "queued work is waited for while requests go on, then both are kept out" {
    var site: Site = undefined;
    try site.init();
    defer site.deinit();

    const io = testing.io;
    var serve: Latch = try .open(io, site.db_path);
    defer serve.close();
    var worker: Latch = try .open(io, site.db_path);
    defer worker.close();
    var doors: Doors = try .open(io, site.db_path);

    try testing.expect(worker.enter(.background));
    try testing.expect(!worker.asked());

    // A job under way: the holder waits for it, no other begins, and people go on saving.
    try testing.expect(!try doors.quiet(awake_ms(io) + 5));
    try testing.expect(worker.asked());
    try testing.expect(serve.enter(.request));
    serve.leave();
    worker.leave();
    try testing.expect(!worker.enter(.background));
    try testing.expect(try doors.quiet(awake_ms(io) + 5));

    // A request under way ends first, and none begins after it.
    try testing.expect(serve.enter(.request));
    try testing.expect(!try doors.shut(awake_ms(io) + 5));
    serve.leave();
    try testing.expect(!serve.enter(.request));
    try testing.expect(try doors.shut(awake_ms(io) + 5));
    try testing.expect(!serve.enter(.request));
    try testing.expect(try is_held(io, site.db_path));

    // Gone with whoever had it: nothing is left held by the files.
    doors.close();
    try testing.expect(!try is_held(io, site.db_path));
    try testing.expect(serve.enter(.request));
    serve.leave();
    try testing.expect(worker.enter(.background));
    worker.leave();
}

test "a site is held by one holder at a time" {
    var site: Site = undefined;
    try site.init();
    defer site.deinit();

    const io = testing.io;
    var first: Doors = try .open(io, site.db_path);
    defer first.close();
    var second: Doors = try .open(io, site.db_path);
    defer second.close();

    try testing.expect(try first.quiet(awake_ms(io)));
    try testing.expect(!try second.quiet(awake_ms(io)));
}

test "a limit runs out on either clock, and a time of day set back does not prolong it" {
    const limit: Limit = .{
        .allowed_ms = 10_000,
        .boot_ms = 5_000,
        .real_ms = 1_000_000,
    };

    try testing.expectEqual(@as(i64, 10_000), limit.left_at(5_000, 1_000_000));
    try testing.expectEqual(@as(i64, 6_000), limit.left_at(9_000, 1_004_000));
    try testing.expectEqual(@as(i64, 0), limit.left_at(15_000, 1_010_000));
    // Asleep for an hour: its own clock stood still, the time of day it was told did not.
    try testing.expectEqual(@as(i64, 0), limit.left_at(6_000, 4_600_000));
    try testing.expectEqual(@as(i64, 0), limit.left_at(15_000, 900_000));
    try testing.expectEqual(@as(i64, 9_000), limit.left_at(6_000, 900_000));
}
