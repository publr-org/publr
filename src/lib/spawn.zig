//! Starting another program without copying this one. `std.process.spawn` forks on Linux, and
//! the kernel books a fork as needing every writable page this process reserved, again: a
//! server that reserved more than half of a small VM could not start a child at all. libc's
//! `posix_spawn` starts the program without that copy (musl and glibc clone with the memory
//! shared, macOS has its own), so the child is booked only for what it reserves itself.
const std = @import("std");

/// WASI has no processes: in the browser build nothing is started, nothing runs to end or stop.
const has_processes = @import("builtin").os.tag != .wasi;

pub const Error = error{
    /// The system had no memory or no process slot to start it with.
    SystemResources,
    /// The program could not be started: missing, not executable, refused.
    SpawnFailed,
};

extern "c" fn posix_spawn(
    pid: *std.c.pid_t,
    path: [*:0]const u8,
    file_actions: ?*const anyopaque,
    attributes: ?*const anyopaque,
    argv: [*:null]const ?[*:0]const u8,
    environment: [*:null]const ?[*:0]const u8,
) c_int;

extern "c" fn posix_spawnattr_init(attributes: *Attributes) c_int;
extern "c" fn posix_spawnattr_destroy(attributes: *Attributes) c_int;
extern "c" fn posix_spawnattr_setflags(attributes: *Attributes, flags: c_short) c_int;
extern "c" fn posix_spawnattr_setsigdefault(
    attributes: *Attributes,
    signals: *const std.posix.sigset_t,
) c_int;
extern "c" fn posix_spawnattr_setsigmask(
    attributes: *Attributes,
    signals: *const std.posix.sigset_t,
) c_int;

/// `posix_spawnattr_t`: a pointer on macOS, a struct of a few hundred bytes on glibc and musl;
/// room for any of them.
const Attributes = extern struct {
    bytes: [512]u8 align(16) = undefined,
};

/// The same on macOS, glibc and musl.
const set_signal_defaults: c_short = 0x04;
const set_signal_mask: c_short = 0x08;

/// `argv[0]` run with `argv`, with this process's environment, standard streams and folder.
/// Its process id, to see whether it ended or to stop it.
///
/// The child starts with SIGTERM and SIGINT at their defaults and nothing blocked: `serve`
/// ignores or blocks them to hear them through its event loop, and a child that inherited that
/// would ignore a stop sent before its own code ran, leaving whoever waits on it waiting.
pub fn start(argv: [*:null]const ?[*:0]const u8) Error!std.c.pid_t {
    const program = argv[0] orelse unreachable;
    var pid: std.c.pid_t = 0;

    std.debug.assert(program[0] != 0);

    if (comptime !has_processes) {
        return error.SpawnFailed;
    }

    var attributes: Attributes = .{};

    if (posix_spawnattr_init(&attributes) != 0) {
        return error.SystemResources;
    }

    defer _ = posix_spawnattr_destroy(&attributes);

    var defaults = std.posix.sigemptyset();
    const unblocked = std.posix.sigemptyset();

    std.posix.sigaddset(&defaults, .TERM);
    std.posix.sigaddset(&defaults, .INT);

    const flags = set_signal_defaults | set_signal_mask;
    const refused = posix_spawnattr_setsigdefault(&attributes, &defaults) != 0 or
        posix_spawnattr_setsigmask(&attributes, &unblocked) != 0 or
        posix_spawnattr_setflags(&attributes, flags) != 0;

    if (refused) {
        return error.SpawnFailed;
    }

    const result = posix_spawn(
        &pid,
        program,
        null,
        @ptrCast(&attributes),
        argv,
        @ptrCast(std.c.environ),
    );

    if (result != 0) {
        const code: std.c.E = @fromBackingInt(@intCast(result));

        return switch (code) {
            .NOMEM, .AGAIN => error.SystemResources,
            else => error.SpawnFailed,
        };
    }

    std.debug.assert(pid > 0);

    return pid;
}

/// Whether the process has ended; reaped, without waiting, when it has.
pub fn ended(pid: std.c.pid_t) bool {
    std.debug.assert(pid > 0);

    if (comptime !has_processes) {
        return true;
    }

    var status: c_int = 0;
    const reaped = std.c.waitpid(pid, &status, std.c.W.NOHANG);

    std.debug.assert(reaped == 0 or reaped == pid or reaped == -1);

    return reaped == pid or reaped == -1;
}

/// Asks the process to stop, and waits until it has.
pub fn stop(pid: std.c.pid_t) void {
    std.debug.assert(pid > 0);

    if (comptime !has_processes) {
        return;
    }

    var status: c_int = 0;

    _ = std.c.kill(pid, .TERM);

    const reaped = std.c.waitpid(pid, &status, 0);

    std.debug.assert(reaped == pid or reaped == -1);
}

test "a program started without a copy of this process runs, ends and is reaped" {
    const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", "exit 0" };
    const pid = try start(&argv);
    var waited: u32 = 0;

    while (!ended(pid) and waited < 500) : (waited += 1) {
        const pause: std.c.timespec = .{
            .sec = 0,
            .nsec = 10 * std.time.ns_per_ms,
        };

        _ = std.c.nanosleep(&pause, null);
    }

    try std.testing.expect(waited < 500);
}

test "a program that is not there is refused, not started" {
    const argv = [_:null]?[*:0]const u8{"/nonexistent/publr-test-program"};
    const started = start(&argv);

    // musl reports a missing program from posix_spawn itself; a libc that reports it only
    // from the child sees the child end at once.
    if (started) |pid| {
        stop(pid);
    } else |err| {
        try std.testing.expectEqual(error.SpawnFailed, err);
    }
}

test "a child of a process that ignores SIGTERM still stops on it, even straight after starting" {
    const ignore: std.posix.Sigaction = .{
        .handler = .{
            .handler = std.posix.SIG.IGN,
        },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var before: std.posix.Sigaction = undefined;
    std.posix.sigaction(.TERM, &ignore, &before);
    defer std.posix.sigaction(.TERM, &before, null);

    const argv = [_:null]?[*:0]const u8{ "/bin/sleep", "30" };
    const pid = try start(&argv);

    // `stop` waits for it: a child that kept ignoring SIGTERM would hang this test.
    stop(pid);

    try std.testing.expect(ended(pid));
}
