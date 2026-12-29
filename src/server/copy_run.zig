//! A command run in another copy of this site for a caller elsewhere (`--env <name>` over
//! `/api/cli` and `/mcp`): `publr --env <name> …` as a child process the server never waits
//! for. Its output pipes join the server's loop (`ctx.watch`): what it writes goes into the
//! answer's file as it comes, escaped into the JSON (`answer_file.zig`), its errors are kept
//! (at most `err_bytes_max`), and once both pipes have ended the request is routed again with
//! the run at hand (`of`), its exit code known, to write the answer's end. Where no file can
//! be made the output is kept in memory instead, at most `out_bytes_max`.
const std = @import("std");
const builtin = @import("builtin");
const http = @import("../lib/http.zig");
const answer_file = @import("answer_file.zig");
const Project = @import("project.zig").Project;

const allocator = std.heap.page_allocator;

/// The copy's errors kept for the answer; past it they are cut, and the answer says so.
pub const err_bytes_max: u32 = 1 << 20;
/// The copy's output kept in memory where no answer file can be made.
pub const out_bytes_max: u32 = 16 << 20;
/// Reads of `read_bytes` from one pipe each time the loop finds it readable: escaping
/// 128 KiB into the answer takes about a millisecond, then others get a turn.
const reads_per_turn: u32 = 2;
const read_bytes: u32 = 64 << 10;

/// Where a child's descriptors can be watched by the loop.
pub const supported = builtin.os.tag != .windows and builtin.os.tag != .wasi;

pub const Started = enum {
    /// Running: the handler returns, and the request comes back with the run.
    started,
    /// Every watching place is taken: ask again in a moment.
    busy,
    /// Nothing can be watched here (an app made by `offline`): run it another way.
    unwatched,
    /// The process could not be started.
    failed,
};

pub const Run = struct {
    work: http.Work = .{
        .run = &never_run,
        .release = &release,
        .ready = &ready,
    },
    arena_state: std.heap.ArenaAllocator,
    io: std.Io,
    child: std.process.Child = undefined,
    /// The answer's file, output written into it as it comes; while `filed`.
    file: answer_file.AnswerFile = undefined,
    filed: bool = false,
    /// The output, where no file could be made.
    memory: std.ArrayList(u8) = .empty,
    err: std.ArrayList(u8) = .empty,
    /// Output or errors past their room were left out.
    cut: bool = false,
    /// The disk took every byte of the output.
    written: bool = true,
    code: u8 = 1,

    /// The output written so far, where it is kept in memory.
    pub fn out(run: *const Run) []const u8 {
        std.debug.assert(!run.filed or run.memory.items.len == 0);
        std.debug.assert(run.memory.items.len <= out_bytes_max);

        return run.memory.items;
    }

    /// The errors, with a line saying so when some were left out.
    pub fn errors(run: *Run) error{OutOfMemory}![]const u8 {
        std.debug.assert(run.err.items.len <= err_bytes_max);
        std.debug.assert(run.child.stdout == null and run.child.stderr == null);

        if (!run.cut) {
            return run.err.items;
        }

        try run.err.appendSlice(run.arena_state.allocator(), "publr: the copy's answer was " ++
            "longer than this server keeps; part of it is left out\n");

        return run.err.items;
    }

    /// The answer's file as the response's body, `tail` after the output; false when the
    /// disk would not take it (the file is gone then).
    pub fn send(run: *Run, response: *http.Response, tail: []const u8) http.Error!bool {
        std.debug.assert(run.filed);
        std.debug.assert(tail.len > 0);

        run.filed = false;

        if (!run.written) {
            run.file.discard();
            return false;
        }

        return run.file.send(response, tail);
    }

    /// The answer's text, where the output went into its file, for the errors after it.
    pub fn text(run: *Run) *std.Io.Writer {
        std.debug.assert(run.filed);

        return run.file.text();
    }
};

/// The run a request routed again comes back with; null for any other work.
pub fn of(work: *http.Work) ?*Run {
    if (work.release != &release) {
        return null;
    }

    return @fieldParentPtr("work", work);
}
/// `argv` started in `project`'s folder, its output going into an answer file that begins
/// with `head` (the JSON up to the opening quote of the text), or kept in memory when there is
/// no `head` (a small answer the handler reads), and the request handed to the loop until it
/// ends.
/// loop until it ends.
pub fn start(
    ctx: *http.Context,
    project: *const Project,
    argv: []const []const u8,
    head: ?[]const u8,
) error{OutOfMemory}!Started {
    std.debug.assert(argv.len > 0);
    std.debug.assert(project.folder.len > 0);

    if (comptime !supported) {
        return .unwatched;
    }

    const run = try allocator.create(Run);

    run.* = .{
        .arena_state = .init(allocator),
        .io = project.io,
    };

    if (!spawned(run, project, argv, head)) {
        run.arena_state.deinit();
        allocator.destroy(run);
        return .failed;
    }

    const handles = [_]http.Fd{ run.child.stdout.?.handle, run.child.stderr.?.handle };
    // Dropped error: every watching place taken is said to the caller as `busy`.
    const watching = ctx.watch(&run.work, &handles) catch {
        release(&run.work);
        return .busy;
    };

    if (!watching) {
        release(&run.work);
        return .unwatched;
    }

    return .started;
}

/// The answer's file opened and the child started, its pipes not blocking; false when it
/// could not be (the file is gone then).
fn spawned(run: *Run, project: *const Project, argv: []const []const u8, head: ?[]const u8) bool {
    std.debug.assert(argv.len > 0);
    std.debug.assert(head == null or head.?.len > 0);

    const arena = run.arena_state.allocator();

    const at = if (head != null) project.db_path else "";
    // Dropped error: out of memory for the file's buffers keeps the output in memory instead.
    run.filed = at.len > 0 and (run.file.open(project.io, arena, at, head.?) catch false);

    run.child = std.process.spawn(project.io, .{
        .argv = argv,
        .cwd = .{
            .path = project.folder,
        },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        // Dropped error: said in the log; the caller answers that the copy could not be reached.
    }) catch |err| {
        std.log.warn("a command in a copy: {s} did not start: {t}", .{ argv[0], err });

        if (run.filed) {
            run.file.discard();
        }

        return false;
    };

    nonblocking(run.child.stdout.?.handle);
    nonblocking(run.child.stderr.?.handle);

    return true;
}

fn nonblocking(handle: std.Io.File.Handle) void {
    std.debug.assert(supported);

    const system = std.posix.system;
    const flags = system.fcntl(handle, std.posix.F.GETFL, @as(usize, 0));
    const wanted = @as(usize, @intCast(flags)) |
        @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");

    std.debug.assert(flags >= 0);

    _ = system.fcntl(handle, std.posix.F.SETFL, wanted);
}

/// Never called: the loop reads the pipes, no thread runs anything.
fn never_run(work: *http.Work) void {
    std.debug.assert(work.ready != null);
    std.debug.assert(!work.done.load(.acquire));
}

/// What the pipe `which` (0 output, 1 errors) holds now, read without waiting; true once it
/// has ended and is closed. Once both have, the child is waited for: it has closed its
/// output, so it is exiting.
fn ready(work: *http.Work, which: u32) bool {
    const run = of(work).?;
    const pipe = if (which == 0) &run.child.stdout else &run.child.stderr;

    std.debug.assert(which < 2);
    std.debug.assert(pipe.* != null);

    var buffer: [read_bytes]u8 = undefined;
    var reads: u32 = 0;

    while (reads < reads_per_turn) : (reads += 1) {
        const got = std.posix.read(pipe.*.?.handle, &buffer) catch |err| switch (err) {
            error.WouldBlock => return false,
            // Dropped error: a pipe that fails is read as ended; the exit code says the rest.
            else => 0,
        };

        if (got == 0) {
            pipe.*.?.close(run.io);
            pipe.* = null;
            ended(run);
            return true;
        }

        took(run, which, buffer[0..got]);
    }

    return false;
}

fn took(run: *Run, which: u32, bytes: []const u8) void {
    std.debug.assert(bytes.len > 0);
    std.debug.assert(which < 2);

    const arena = run.arena_state.allocator();

    if (which == 1) {
        return keep(run, &run.err, arena, bytes, err_bytes_max);
    }

    if (!run.filed) {
        return keep(run, &run.memory, arena, bytes, out_bytes_max);
    }

    // Dropped error: a disk that refuses is said once the answer goes out (`written`).
    run.file.text().writeAll(bytes) catch {
        run.written = false;
    };
}

fn keep(
    run: *Run,
    list: *std.ArrayList(u8),
    arena: std.mem.Allocator,
    bytes: []const u8,
    max: u32,
) void {
    std.debug.assert(list.items.len <= max);
    std.debug.assert(bytes.len > 0);

    const room = @min(bytes.len, max - list.items.len);

    // Dropped error: out of memory is said in the answer as output left out (`cut`).
    list.appendSlice(arena, bytes[0..room]) catch {
        run.cut = true;
        return;
    };

    run.cut = run.cut or room < bytes.len;
}

fn ended(run: *Run) void {
    std.debug.assert(run.child.id != null);

    if (run.child.stdout != null or run.child.stderr != null) {
        return;
    }

    // Dropped error: said in the log; the answer keeps exit code 1.
    const term = run.child.wait(run.io) catch |err| {
        std.log.warn("a command in a copy was not waited for: {t}", .{err});
        return;
    };

    run.code = switch (term) {
        .exited => |code| code,
        else => 1,
    };
}

/// The request was answered, or went away, or the server is stopping: a child still running
/// is ended, its pipes and the answer's file closed.
fn release(work: *http.Work) void {
    const run = of(work).?;

    std.debug.assert(run.memory.items.len <= out_bytes_max);

    if (run.child.id != null) {
        run.child.kill(run.io);
    }

    if (run.filed) {
        run.file.discard();
    }

    run.arena_state.deinit();
    allocator.destroy(run);
}
