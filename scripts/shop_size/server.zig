//! What a step cost the site's server, the process that does the work of every command an
//! agent runs on a served site: its CPU time and instructions between two samples, and its
//! peak memory so far. Found by the port in `publr.db.serve` beside its database (`lsof`).
//! macOS reads `proc_pid_rusage` (instructions included); Linux reads `/proc` (no
//! instructions: they need perf).
const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;

pub const Sample = struct {
    pid: i32 = 0,
    cpu_nanoseconds: u64 = 0,
    instructions: u64 = 0,
    peak_bytes: u64 = 0,
};

pub const Cost = struct {
    cpu_milliseconds: u64 = 0,
    /// Zero where they are not read (Linux).
    instructions: u64 = 0,
    /// The server's peak memory since it started, after the step.
    peak_bytes: u64 = 0,
};

pub fn between(before: Sample, after: Sample) Cost {
    std.debug.assert(after.pid >= 0);
    std.debug.assert(before.pid >= 0);

    // A server started during the step (an idle branch woken) counts from zero.
    const same = before.pid == after.pid;
    const cpu_before = if (same) before.cpu_nanoseconds else 0;
    const instructions_before = if (same) before.instructions else 0;

    return .{
        .cpu_milliseconds = (after.cpu_nanoseconds -| cpu_before) / std.time.ns_per_ms,
        .instructions = after.instructions -| instructions_before,
        .peak_bytes = after.peak_bytes,
    };
}

/// The server answering for the database at `db` (`<folder>/data/publr.db`), measured now;
/// an empty sample when none runs.
pub fn sample(io: std.Io, arena: Allocator, db: []const u8) Sample {
    std.debug.assert(db.len > 0);
    std.debug.assert(std.fs.path.isAbsolute(db));

    const pid = pid_of(io, arena, db) catch return .{};

    return measure(io, arena, pid) catch .{
        .pid = pid,
    };
}

pub const Serving = struct {
    port: u16,
    /// Where visitors reach it, and its admin.
    url: []const u8,
    admin: []const u8,
};

/// What `publr.db.serve` beside the database says of the server answering for it:
/// `<port> <key> <build> <url> <admin>`.
pub fn serving(io: std.Io, arena: Allocator, db: []const u8) !Serving {
    std.debug.assert(db.len > 0);
    std.debug.assert(std.fs.path.isAbsolute(db));

    const path = try std.fmt.allocPrint(arena, "{s}.serve", .{db});
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4096));
    var words = std.mem.tokenizeAny(u8, text, " \n");
    const port = try std.fmt.parseInt(u16, words.next() orelse return error.NotServed, 10);

    _ = words.next();
    _ = words.next();

    return .{
        .port = port,
        .url = words.next() orelse return error.NotServed,
        .admin = words.next() orelse "",
    };
}

fn pid_of(io: std.Io, arena: Allocator, db: []const u8) !i32 {
    std.debug.assert(db.len > 0);
    std.debug.assert(std.fs.path.isAbsolute(db));

    const port = (try serving(io, arena, db)).port;
    const address = try std.fmt.allocPrint(arena, "-iTCP:{d}", .{port});
    const found = try std.process.run(arena, io, .{
        .argv = &.{ "lsof", "-t", "-sTCP:LISTEN", address },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    });
    const first = std.mem.trim(u8, found.stdout[0 .. std.mem.indexOfScalar(
        u8,
        found.stdout,
        '\n',
    ) orelse found.stdout.len], " ");

    return std.fmt.parseInt(i32, first, 10);
}

fn measure(io: std.Io, arena: Allocator, pid: i32) !Sample {
    std.debug.assert(pid > 0);
    std.debug.assert(builtin.os.tag != .freestanding);

    return switch (builtin.os.tag) {
        .macos => darwin(pid),
        .linux => linux(io, arena, pid),
        else => .{
            .pid = pid,
        },
    };
}

/// `struct rusage_info_v4` (`<sys/resource.h>`), as far as its instructions and cycles.
const RusageInfo = extern struct {
    uuid: [16]u8,
    user_time: u64,
    system_time: u64,
    /// v0 to v2 after the times: wakeups, page-ins, sizes, start and exit, the children's,
    /// disk bytes.
    rest_v2: [16]u64,
    /// v3: time by quality of service, billed and serviced time.
    rest_v3: [9]u64,
    logical_writes: u64,
    lifetime_max_phys_footprint: u64,
    instructions: u64,
    cycles: u64,
    billed_energy: u64,
    serviced_energy: u64,
    interval_max_phys_footprint: u64,
    runnable_time: u64,
};

const rusage_info_v4: c_int = 4;

extern "c" fn proc_pid_rusage(pid: c_int, flavor: c_int, buffer: *RusageInfo) c_int;
extern "c" fn mach_timebase_info(info: *TimebaseInfo) c_int;

const TimebaseInfo = extern struct {
    numer: u32,
    denom: u32,
};

fn darwin(pid: i32) !Sample {
    std.debug.assert(pid > 0);
    std.debug.assert(@sizeOf(RusageInfo) == 16 + 8 * 35);

    var info: RusageInfo = undefined;
    var base: TimebaseInfo = undefined;

    if (proc_pid_rusage(pid, rusage_info_v4, &info) != 0) {
        return error.NotRead;
    }

    if (mach_timebase_info(&base) != 0) {
        return error.NotRead;
    }

    // The times are in Mach ticks: nanoseconds after the timebase.
    const ticks = info.user_time + info.system_time;

    return .{
        .pid = pid,
        .cpu_nanoseconds = ticks * base.numer / @max(base.denom, 1),
        .instructions = info.instructions,
        .peak_bytes = info.lifetime_max_phys_footprint,
    };
}

fn linux(io: std.Io, arena: Allocator, pid: i32) !Sample {
    std.debug.assert(pid > 0);
    std.debug.assert(builtin.os.tag == .linux);

    const status = try proc_file(io, arena, pid, "status");
    const stat = try proc_file(io, arena, pid, "stat");
    const peak_kib = kib_of(status, "VmHWM:") orelse 0;
    // After the name in parentheses: fields 14 and 15 (utime, stime) in clock ticks of 1/100 s.
    const name_end = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return error.NotRead;
    var fields = std.mem.tokenizeScalar(u8, stat[name_end + 1 ..], ' ');
    var ticks: u64 = 0;
    var index: u32 = 3;

    while (fields.next()) |value| : (index += 1) {
        if (index == 14 or index == 15) {
            ticks += std.fmt.parseInt(u64, value, 10) catch 0;
        }

        if (index == 15) {
            break;
        }
    }

    return .{
        .pid = pid,
        .cpu_nanoseconds = ticks * 10 * std.time.ns_per_ms,
        .peak_bytes = peak_kib * 1024,
    };
}

/// `/proc/<pid>/<name>`, read to its end: its size says 0 whatever it holds.
fn proc_file(io: std.Io, arena: Allocator, pid: i32, name: []const u8) ![]const u8 {
    std.debug.assert(pid > 0);
    std.debug.assert(name.len > 0);

    const path = try std.fmt.allocPrint(arena, "/proc/{d}/{s}", .{ pid, name });
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);

    return reader.interface.allocRemaining(arena, .limited(64 << 10));
}

fn kib_of(status: []const u8, name: []const u8) ?u64 {
    std.debug.assert(name.len > 0);
    std.debug.assert(name[name.len - 1] == ':');

    const at = std.mem.indexOf(u8, status, name) orelse return null;
    const rest = status[at + name.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
    const value = std.mem.trim(u8, rest[0..end], " \tkB");

    return std.fmt.parseInt(u64, value, 10) catch null;
}

/// The server's log: the site's `.publr/serve.log`, a branch's `data/serve.log` in its folder.
pub fn log_path(arena: Allocator, folder: []const u8, branch: ?[]const u8) ![]const u8 {
    std.debug.assert(folder.len > 0);
    std.debug.assert(std.fs.path.isAbsolute(folder));

    const name = branch orelse return std.fs.path.join(arena, &.{ folder, ".publr", "serve.log" });

    return std.fs.path.join(arena, &.{ folder, "data", "branches", name, "data", "serve.log" });
}

pub fn log_size(io: std.Io, path: []const u8) u64 {
    std.debug.assert(path.len > 0);
    std.debug.assert(std.fs.path.isAbsolute(path));

    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return 0;

    return stat.size;
}

/// The first line the server logged past `from` that says a request ran out of memory
/// (`request arena full`, `out of memory`), or null.
pub fn memory_line(io: std.Io, arena: Allocator, path: []const u8, from: u64) ?[]const u8 {
    std.debug.assert(path.len > 0);
    std.debug.assert(from < 1 << 50);

    const size = log_size(io, path);

    if (size <= from) {
        return null;
    }

    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    const text = arena.alloc(u8, @min(size - from, 4 << 20)) catch return null;
    const read = file.readPositionalAll(io, text, from) catch return null;
    var lines = std.mem.tokenizeScalar(u8, text[0..read], '\n');

    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "arena full") != null or
            std.mem.indexOf(u8, line, "out of memory") != null) return line;
    }

    return null;
}

test "a server started during a step counts from zero" {
    const before: Sample = .{
        .pid = 7,
        .cpu_nanoseconds = 5 * std.time.ns_per_ms,
        .instructions = 100,
        .peak_bytes = 10,
    };
    const later: Sample = .{
        .pid = 7,
        .cpu_nanoseconds = 9 * std.time.ns_per_ms,
        .instructions = 150,
        .peak_bytes = 12,
    };
    var other = later;

    other.pid = 8;

    try std.testing.expectEqual(@as(u64, 4), between(before, later).cpu_milliseconds);
    try std.testing.expectEqual(@as(u64, 50), between(before, later).instructions);
    try std.testing.expectEqual(@as(u64, 150), between(before, other).instructions);
    try std.testing.expectEqual(@as(?u64, 1234), kib_of("Name: x\nVmHWM:\t  1234 kB\n", "VmHWM:"));
}

test "a running process is measured: its peak memory, and its CPU time once it has used some" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) {
        return error.SkipZigTest;
    }

    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();

    const pid: i32 = @intCast(std.c.getpid());
    var measured = try measure(std.testing.io, state.allocator(), pid);
    var spun: u64 = 0;

    while (measured.cpu_nanoseconds == 0 and spun < 1 << 32) : (spun += 1) {
        std.mem.doNotOptimizeAway(spun);

        if (spun % (1 << 24) == 0) {
            measured = try measure(std.testing.io, state.allocator(), pid);
        }
    }

    try std.testing.expectEqual(pid, measured.pid);
    try std.testing.expect(measured.peak_bytes > 0);
    try std.testing.expect(measured.cpu_nanoseconds > 0);
}
