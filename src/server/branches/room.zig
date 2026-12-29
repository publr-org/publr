//! Room for one more copy where copies share the live server's machine (a host running
//! many sites): when the machine's free memory is short of what a starting copy takes, the
//! copy running longest is stopped first, then the next, never the live copy or the copy
//! answering. Any number of copies may exist; as many run as fit, and a stopped one starts
//! again when asked for.
const std = @import("std");
const host_module = @import("host.zig");
const place = @import("place.zig");
const process = @import("process.zig");
const starting = @import("starting.zig");

const Host = host_module.Host;

/// What a starting copy takes, with headroom: a running one holds about 60 MB.
pub const copy_room_mib: u64 = 96;
const meminfo_bytes_max: u32 = 8 << 10;
const stopped_max: u32 = 64;

/// Stops the copies running longest until a new one fits; nothing where copies run on a
/// machine of their own, or where the machine's memory cannot be read.
pub fn make(
    host: *Host,
    arena: std.mem.Allocator,
    starting_name: []const u8,
    live: []const u8,
) !void {
    std.debug.assert(starting_name.len > 0);
    std.debug.assert(host.current_len > 0);

    if (!process.copies_routed()) {
        return;
    }

    var stopped: u32 = 0;

    while (stopped < stopped_max) : (stopped += 1) {
        const available = available_mib(host.io) orelse return;

        if (available >= copy_room_mib) {
            return;
        }

        const oldest = try oldest_running(host, arena, starting_name, live) orelse return;

        std.log.info("branches: stopping {s} to make room for {s}", .{ oldest, starting_name });

        const found = (try host.locate(arena, oldest)).?;

        _ = try process.stop(host.io, arena, found.db_path);
    }
}

/// As `make`, for a server that answers requests, never waiting: the copy running longest
/// asked to stop (its answer never waited for) and `error.MakingRoom` answered, the table
/// keeping it as stopping, until the new one fits, the ones asked gone, or none is left to
/// stop. One asked that has not stopped within `process.stop_wait_ms` is no longer counted.
pub fn make_without_waiting(
    host: *Host,
    arena: std.mem.Allocator,
    starting_name: []const u8,
    live: []const u8,
) !void {
    std.debug.assert(starting_name.len > 0);
    std.debug.assert(host.current_len > 0);

    if (!process.copies_routed()) {
        return;
    }

    const available = available_mib(host.io) orelse return;

    if (available >= copy_room_mib) {
        return;
    }

    const now_ms = @max(std.Io.Timestamp.now(host.io, .awake).toMilliseconds(), 1);

    // Copies already asked to stop free memory as they go: waited for, without waiting.
    if (starting.stopping_since(&host.starting, starting_name)) |since_ms| {
        if (now_ms - since_ms < process.stop_wait_ms) {
            return error.MakingRoom;
        }
    }

    const oldest = try oldest_running(host, arena, starting_name, live) orelse return;
    const found = (try host.locate(arena, oldest)).?;

    std.log.info("branches: stopping {s} to make room for {s}", .{ oldest, starting_name });
    _ = try process.ask_stop(host.io, arena, found.db_path);
    starting.mark(&host.starting, oldest, now_ms, true);

    return error.MakingRoom;
}

/// The copy whose server started longest ago, by its session file; never the one answering,
/// the live copy, or the one starting. Null when none runs.
fn oldest_running(
    host: *Host,
    arena: std.mem.Allocator,
    starting_name: []const u8,
    live: []const u8,
) !?[]const u8 {
    std.debug.assert(starting_name.len > 0);
    std.debug.assert(live.len > 0);

    var oldest: ?[]const u8 = null;
    var oldest_ns: i96 = std.math.maxInt(i96);
    var names: std.ArrayList([]const u8) = .empty;

    try names.append(arena, place.production);

    for ([_]place.Kind{ .environment, .branch }) |kind| {
        try names.appendSlice(arena, try place.list(host.io, arena, host.data(), kind));
    }

    for (names.items) |name| {
        const skipped = std.mem.eql(u8, name, host.current_name()) or
            std.mem.eql(u8, name, live) or std.mem.eql(u8, name, starting_name);

        if (skipped) {
            continue;
        }

        const found = try host.locate(arena, name) orelse continue;
        const started_ns = try started_at(host.io, arena, found.db_path) orelse continue;

        if (started_ns < oldest_ns) {
            oldest_ns = started_ns;
            oldest = name;
        }
    }

    return oldest;
}

/// When the server of the database at `db_path` started: its session file's time; null when
/// none runs.
fn started_at(io: std.Io, arena: std.mem.Allocator, db_path: []const u8) !?i96 {
    std.debug.assert(db_path.len > 0);

    if (try process.running(io, arena, db_path) == null) {
        return null;
    }

    const session_path = try std.fmt.allocPrint(arena, "{s}.serve", .{db_path});
    const stat = std.Io.Dir.cwd().statFile(io, session_path, .{}) catch return null;

    return stat.mtime.nanoseconds;
}

/// `MemAvailable` from the kernel, in MiB; null where it cannot be read (not Linux).
fn available_mib(io: std.Io) ?u64 {
    var buffer: [meminfo_bytes_max]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io, "/proc/meminfo", &buffer) catch return null;

    std.debug.assert(text.len <= buffer.len);

    return parse_available(text);
}

fn parse_available(text: []const u8) ?u64 {
    std.debug.assert(text.len < 1 << 24);

    var lines = std.mem.splitScalar(u8, text, '\n');

    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "MemAvailable:")) {
            continue;
        }

        var words = std.mem.tokenizeAny(u8, line["MemAvailable:".len..], " \t");
        const kib = std.fmt.parseInt(u64, words.next() orelse return null, 10) catch return null;

        return kib / 1024;
    }

    return null;
}

test "free memory is read from the kernel's own numbers" {
    const text = "MemTotal:  262144 kB\nMemFree:  1000 kB\nMemAvailable:   102400 kB\n";

    try std.testing.expectEqual(@as(?u64, 100), parse_available(text));
    try std.testing.expect(parse_available("MemTotal: 1 kB\n") == null);
}
