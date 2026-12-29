//! A command run in another copy with no request waiting for it: what the server's own loop
//! asks a copy now and then (an approval waiting there). `publr --env <name> …` is started as
//! a child writing its output into a file of its own, gone from its folder at once, and the
//! loop looks at it on its next turns (`poll`): never waited for. Its output is read once it
//! has exited, at most `out_bytes_max`; one still running after `run_ms_max` is ended.
const std = @import("std");
const builtin = @import("builtin");
const spill = @import("operator/spill.zig");
const Project = @import("project.zig").Project;

/// The output read back; past it the answer is taken as failed.
pub const out_bytes_max: u32 = 1 << 20;
/// How long a command may run before it is ended.
pub const run_ms_max: i64 = 30_000;

/// Where children can be looked at without waiting.
pub const supported = builtin.os.tag != .windows and builtin.os.tag != .wasi;

pub const Polled = struct {
    pid: std.posix.pid_t,
    out: std.Io.File,
    started_ms: i64,
};

/// How a command ended: its exit code and output; `code` 1 and no output when it could not
/// be read or ran too long.
pub const Ended = struct {
    code: u8,
    out: []const u8,
};

/// `argv` started in `project`'s folder; null where it cannot be (logged).
pub fn start(
    project: *const Project,
    arena: std.mem.Allocator,
    argv: []const []const u8,
    now_ms: i64,
) error{OutOfMemory}!?Polled {
    std.debug.assert(argv.len > 0);
    std.debug.assert(now_ms >= 0);

    if (comptime !supported) {
        return null;
    }

    if (project.db_path.len == 0 or project.folder.len == 0) {
        return null;
    }

    const io = project.io;
    const path = try spill.path_of(io, arena, project.db_path);
    const cwd = std.Io.Dir.cwd();
    const out = cwd.createFile(io, path, .{
        .read = true,
        .permissions = .fromMode(0o600),
        .exclusive = true,
        // Dropped error: said in the log; the caller looks again later.
    }) catch |err| {
        std.log.warn("a command in a copy: {s}: {t}", .{ path, err });
        return null;
    };

    // Dropped error: a file still named is removed by the next sweep (`spill.sweep`).
    cwd.deleteFile(io, path) catch |err| {
        std.log.info("{s}: {t}; swept later", .{ path, err });
    };

    const child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{
            .path = project.folder,
        },
        .stdin = .ignore,
        .stdout = .{
            .file = out,
        },
        .stderr = .ignore,
        // Dropped error: said in the log; the caller looks again later.
    }) catch |err| {
        std.log.warn("a command in a copy did not start: {t}", .{err});
        out.close(io);
        return null;
    };

    return .{
        .pid = child.id.?,
        .out = out,
        .started_ms = now_ms,
    };
}

/// Null while the command runs; how it ended once it has (the child reaped, its file read
/// and closed).
pub fn poll(polled: *Polled, io: std.Io, arena: std.mem.Allocator, now_ms: i64) ?Ended {
    std.debug.assert(polled.pid > 0);
    std.debug.assert(now_ms >= polled.started_ms);

    // Nothing was ever started: `start` answers null.
    if (comptime !supported) {
        return .{
            .code = 1,
            .out = "",
        };
    }

    var status: c_int = 0;
    const reaped = std.posix.system.waitpid(polled.pid, &status, std.posix.W.NOHANG);

    if (reaped == 0) {
        if (now_ms - polled.started_ms < run_ms_max) {
            return null;
        }

        stop(polled, io);

        return .{
            .code = 1,
            .out = "",
        };
    }

    const bits: u32 = @bitCast(status);
    const exited = reaped == polled.pid and std.posix.W.IFEXITED(bits);
    const code: u8 = if (exited) std.posix.W.EXITSTATUS(bits) else 1;
    const out = read_all(polled.out, io, arena);

    polled.out.close(io);

    return .{
        .code = if (out == null) 1 else code,
        .out = out orelse "",
    };
}

fn read_all(file: std.Io.File, io: std.Io, arena: std.mem.Allocator) ?[]const u8 {
    std.debug.assert(out_bytes_max > 0);

    // Dropped error: an output that cannot be read is the command failing.
    const size = (file.stat(io) catch return null).size;

    if (size > out_bytes_max) {
        return null;
    }

    // Dropped error: out of memory for a small answer is the command failing, said in the log.
    const bytes = arena.alloc(u8, @intCast(size)) catch {
        std.log.warn("a command in a copy: no memory for its {d} bytes", .{size});
        return null;
    };
    // Dropped error: as above, the command failing.
    const got = file.readPositionalAll(io, bytes, 0) catch return null;

    return bytes[0..got];
}

/// The command ended, as it is: killed, reaped, its file closed.
pub fn stop(polled: *Polled, io: std.Io) void {
    std.debug.assert(polled.pid > 0);

    if (comptime !supported) {
        return;
    }

    // Dropped error: one already gone is what was wanted.
    std.posix.kill(polled.pid, .KILL) catch |err| {
        std.log.info("a command in a copy was gone already: {t}", .{err});
    };

    var status: c_int = 0;

    // The child is killed: reaping it is immediate.
    _ = std.posix.system.waitpid(polled.pid, &status, 0);
    polled.out.close(io);
}

test "a command's output is read once it has exited, and one running too long is ended" {
    if (!supported) {
        return error.SkipZigTest;
    }

    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try temporary.dir.realPathFileAlloc(io, ".", arena);
    var harness: @import("../sdk.zig").testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const project: Project = .{
        .connection = &harness.fixture.connection,
        .auth = &harness.auth,
        .io = io,
        .folder = root,
        .db_path = try std.fs.path.join(arena, &.{ root, "publr.db" }),
    };

    var said = (try start(&project, arena, &.{ "/bin/sh", "-c", "echo said; exit 4" }, 1)).?;
    var ended: ?Ended = null;
    var looks: u32 = 0;

    while (ended == null and looks < 500) : (looks += 1) {
        ended = poll(&said, io, arena, 2);

        if (ended == null) {
            try io.sleep(.fromMilliseconds(10), .awake);
        }
    }

    try std.testing.expectEqual(@as(u8, 4), ended.?.code);
    try std.testing.expectEqualStrings("said\n", ended.?.out);

    var slow = (try start(&project, arena, &.{ "/bin/sh", "-c", "sleep 30" }, 1)).?;

    try std.testing.expect(poll(&slow, io, arena, 2) == null);

    const late = poll(&slow, io, arena, 1 + run_ms_max).?;

    try std.testing.expectEqual(@as(u8, 1), late.code);
}
