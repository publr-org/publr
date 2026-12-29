//! The apps' interactive components built again beside the running server (`AppsHost.reload`
//! after a merge, a push, the folder's watch or `publr apps load`): each app whose components
//! changed is lowered by `pjsx_gen` as a child process the server's loop looks at on its turns
//! (`look`), never waited for. The apps loaded before keep serving, their components in
//! memory, until every one is built; then the reload goes on. One app at a time; one that does
//! not build ends it, the apps before still serving.
const std = @import("std");
const builtin = @import("builtin");
const apps_interactive = @import("apps_interactive.zig");

/// Where children can be looked at without waiting.
pub const supported = builtin.os.tag != .windows and builtin.os.tag != .wasi;

/// What `begin` and `look` found: nothing to build or all built (`ready`), still building,
/// or an app that did not build (`failed`, its name in `failed_app`).
pub const State = enum { idle, lowering, ready, failed };

pub const Lowering = struct {
    arena_state: ?std.heap.ArenaAllocator = null,
    /// The apps still to build, the one building first.
    apps: []const []const u8 = &.{},
    next: u32 = 0,
    sdk: []const u8 = "",
    pid: std.posix.pid_t = 0,
    /// The app that did not build, until the next `begin`.
    failed_app: [256]u8 = undefined,
    failed_len: u32 = 0,
    /// The apps folder's stamp when it did not build (`apps_watch.stamp_of`): asked again
    /// unchanged, the load answers that failure instead of building again.
    failed_stamp: u64 = 0,
    /// The SDK being written out on a thread of its own, once per build of the binary.
    writing: ?*Writing = null,
    /// Where the SDK was written out, kept for every later build.
    sdk_buffer: [path_max]u8 = undefined,
    sdk_len: u32 = 0,

    pub fn busy(lowering: *const Lowering) bool {
        std.debug.assert(lowering.next <= lowering.apps.len);

        return lowering.pid != 0 or lowering.writing != null;
    }

    pub fn failed(lowering: *const Lowering) []const u8 {
        std.debug.assert(lowering.failed_len <= lowering.failed_app.len);

        return lowering.failed_app[0..lowering.failed_len];
    }

    /// The apps under `apps_dir` whose components changed, started building: `lowering`;
    /// `ready` when none did; `lowering` too while a build started earlier runs.
    pub fn begin(
        lowering: *Lowering,
        gpa: std.mem.Allocator,
        io: std.Io,
        db_path: []const u8,
        apps_dir: []const u8,
    ) !State {
        std.debug.assert(db_path.len > 0);
        std.debug.assert(apps_dir.len > 0);

        if (comptime !supported) {
            return error.Unsupported;
        }

        if (lowering.busy()) {
            return .lowering;
        }

        lowering.end();
        lowering.failed_len = 0;
        lowering.arena_state = .init(gpa);

        const place: apps_interactive.Place = .{
            .io = io,
            .arena = lowering.arena_state.?.allocator(),
        };

        const apps = try apps_interactive.stale_apps(place, apps_dir);

        if (apps.len == 0) {
            lowering.end();
            return .ready;
        }

        // The SDK written out already: its path kept.
        if (lowering.sdk_len > 0 and tool_there(io, lowering.sdk_buffer[0..lowering.sdk_len])) {
            return lowering.begin_with(io, apps, lowering.sdk_buffer[0..lowering.sdk_len]);
        }

        // Written out on a thread of its own, never the database: the first app is built
        // once it is (`look`).
        lowering.apps = apps;
        lowering.next = 0;
        lowering.writing = try Writing.start(io, db_path);

        return .lowering;
    }

    /// As `begin`, the apps and the SDK found: the first app's build started.
    pub fn begin_with(
        lowering: *Lowering,
        io: std.Io,
        apps: []const []const u8,
        sdk: []const u8,
    ) !State {
        std.debug.assert(apps.len > 0);
        std.debug.assert(lowering.arena_state != null);

        lowering.apps = apps;
        lowering.sdk = sdk;
        lowering.next = 0;

        return lowering.start_next(io);
    }

    /// The SDK being written out, looked at: `lowering` until it is, then the first app's
    /// build started; `failed` when it could not be written.
    fn written(lowering: *Lowering, io: std.Io, writing: *Writing) !State {
        std.debug.assert(lowering.writing == writing);
        std.debug.assert(lowering.pid == 0);

        if (!writing.done.load(.acquire)) {
            return .lowering;
        }

        const len = writing.out_len;

        @memcpy(lowering.sdk_buffer[0..len], writing.out[0..len]);
        lowering.sdk_len = len;
        writing.finish();
        lowering.writing = null;

        if (len == 0) {
            const said = "the SDK";

            @memcpy(lowering.failed_app[0..said.len], said);
            lowering.failed_len = said.len;
            lowering.end();
            return .failed;
        }

        lowering.sdk = lowering.sdk_buffer[0..len];

        return lowering.start_next(io);
    }

    fn start_next(lowering: *Lowering, io: std.Io) !State {
        std.debug.assert(lowering.pid == 0);
        std.debug.assert(lowering.arena_state != null);

        if (lowering.next == lowering.apps.len) {
            lowering.end();
            return .ready;
        }

        const place: apps_interactive.Place = .{
            .io = io,
            .arena = lowering.arena_state.?.allocator(),
        };
        const app_dir = lowering.apps[lowering.next];

        lowering.pid = try apps_interactive.start_lower(place, lowering.sdk, app_dir);

        return .lowering;
    }

    /// The build running, looked at without waiting: `lowering` while it runs (or the next
    /// app's has started), `ready` once every app is built, `failed` when one did not build;
    /// `idle` when nothing builds.
    pub fn look(lowering: *Lowering, io: std.Io) !State {
        std.debug.assert(lowering.next <= lowering.apps.len);

        if (comptime !supported) {
            return .idle;
        }

        if (!lowering.busy()) {
            return .idle;
        }

        if (lowering.writing) |writing| {
            return lowering.written(io, writing);
        }

        var status: c_int = 0;
        const reaped = std.posix.system.waitpid(lowering.pid, &status, std.posix.W.NOHANG);

        if (reaped == 0) {
            return .lowering;
        }

        const bits: u32 = @bitCast(status);
        const built = reaped == lowering.pid and std.posix.W.IFEXITED(bits) and
            std.posix.W.EXITSTATUS(bits) == 0;

        lowering.pid = 0;

        if (!built) {
            const name = std.fs.path.basename(lowering.apps[lowering.next]);
            const kept = @min(name.len, lowering.failed_app.len);

            @memcpy(lowering.failed_app[0..kept], name[0..kept]);
            lowering.failed_len = @intCast(kept);
            lowering.end();
            return .failed;
        }

        lowering.next += 1;

        return lowering.start_next(io);
    }

    /// A build still running ended, and what it held let go: the server is stopping.
    pub fn end(lowering: *Lowering) void {
        std.debug.assert(lowering.next <= lowering.apps.len);

        // Nothing was ever started: `begin` refuses.
        if (comptime !supported) {
            return;
        }

        if (lowering.pid != 0) {
            // Dropped error: one already gone is what was wanted.
            std.posix.kill(lowering.pid, .KILL) catch |err| {
                std.log.info("apps: a build was gone already: {t}", .{err});
            };

            var status: c_int = 0;

            // Killed: reaping it is immediate.
            _ = std.posix.system.waitpid(lowering.pid, &status, 0);
            lowering.pid = 0;
        }

        if (lowering.writing) |writing| {
            writing.finish();
            lowering.writing = null;
        }

        if (lowering.arena_state) |*arena_state| {
            arena_state.deinit();
        }

        lowering.arena_state = null;
        lowering.apps = &.{};
        lowering.next = 0;
        lowering.sdk = "";
    }
};

const path_max: u32 = 4096;

fn tool_there(io: std.Io, sdk: []const u8) bool {
    std.debug.assert(sdk.len > 0);

    var buffer: [path_max]u8 = undefined;
    // Dropped error: a path too long for the buffer is an SDK to write out again.
    const tool = std.fmt.bufPrint(&buffer, "{s}/tools/pjsx_gen", .{sdk}) catch return false;

    // Dropped error: a tool not there is an SDK to write out again.
    std.Io.Dir.cwd().access(io, tool, .{}) catch return false;

    return true;
}

/// The SDK written out beside the database on a thread of its own (`apps_interactive.sdk_of`:
/// files only), the loop looking at `done` on its turns.
const Writing = struct {
    thread: std.Thread = undefined,
    io: std.Io,
    db_path: [path_max]u8 = undefined,
    db_path_len: u32 = 0,
    out: [path_max]u8 = undefined,
    out_len: u32 = 0,
    done: std.atomic.Value(bool) = .init(false),

    const allocator = std.heap.page_allocator;

    fn start(io: std.Io, db_path: []const u8) !*Writing {
        std.debug.assert(db_path.len > 0);

        if (db_path.len > path_max) {
            return error.NameTooLong;
        }

        const writing = try allocator.create(Writing);
        errdefer allocator.destroy(writing);

        writing.* = .{
            .io = io,
            .db_path_len = @intCast(db_path.len),
        };
        @memcpy(writing.db_path[0..db_path.len], db_path);
        writing.thread = try std.Thread.spawn(.{}, run, .{writing});

        return writing;
    }

    fn run(writing: *Writing) void {
        std.debug.assert(!writing.done.load(.acquire));

        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();

        const place: apps_interactive.Place = .{
            .io = writing.io,
            .arena = arena_state.allocator(),
        };
        const db_path = writing.db_path[0..writing.db_path_len];

        // Dropped error: said in the log; the build answers that the SDK is missing.
        if (apps_interactive.sdk_of(place, db_path)) |dir| {
            if (dir.len <= path_max) {
                @memcpy(writing.out[0..dir.len], dir);
                writing.out_len = @intCast(dir.len);
            }
        } else |err| {
            std.log.err("apps: the SDK was not written out: {t}", .{err});
        }

        writing.done.store(true, .release);
    }

    /// The thread waited for, and let go: done already, or the server is stopping.
    fn finish(writing: *Writing) void {
        std.debug.assert(writing.db_path_len > 0);

        writing.thread.join();
        allocator.destroy(writing);
    }
};

test "apps' components are built one app at a time without waiting, and a failure is named" {
    if (!supported) {
        return error.SkipZigTest;
    }

    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    const root = try temporary.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    // A lowering that takes a moment, then writes what it builds (its last word); the app
    // named `broken` does not build.
    try temporary.dir.createDirPath(io, "sdk/tools");
    try temporary.dir.writeFile(io, .{
        .sub_path = "sdk/tools/pjsx_gen",
        .data = "#!/bin/sh\nsleep 0.2\ncase \"$3\" in *broken*) exit 1;; esac\n" ++
            "for out; do :; done\nmkdir -p \"$out\" && echo built > \"$out/render.js\"\n",
        .flags = .{
            .permissions = .fromMode(0o755),
        },
    });

    const folders = [_][]const u8{ "apps/one/interactive", "apps/two/interactive", "apps/broken" };

    for (folders) |dir| {
        try temporary.dir.createDirPath(io, dir);
    }

    var lowering: Lowering = .{};
    defer lowering.end();
    lowering.arena_state = .init(std.testing.allocator);

    const arena = lowering.arena_state.?.allocator();
    const sdk = try std.fs.path.join(arena, &.{ root, "sdk" });
    const apps = [_][]const u8{
        try std.fs.path.join(arena, &.{ root, "apps", "one" }),
        try std.fs.path.join(arena, &.{ root, "apps", "two" }),
    };

    try std.testing.expectEqual(State.lowering, try lowering.begin_with(io, &apps, sdk));
    // Looked at at once, the first is still building: nothing waited.
    try std.testing.expectEqual(State.lowering, try lowering.look(io));

    var state: State = .lowering;
    var looks: u32 = 0;

    while (state == .lowering and looks < 500) : (looks += 1) {
        try io.sleep(.fromMilliseconds(10), .awake);
        state = try lowering.look(io);
    }

    try std.testing.expectEqual(State.ready, state);
    try temporary.dir.access(io, "apps/two/.interactive/render.js", .{});

    lowering.arena_state = .init(std.testing.allocator);

    const broken = [_][]const u8{
        try std.fs.path.join(lowering.arena_state.?.allocator(), &.{ root, "apps", "broken" }),
    };

    const again_sdk = try std.fs.path.join(lowering.arena_state.?.allocator(), &.{ root, "sdk" });

    _ = try lowering.begin_with(io, &broken, again_sdk);
    state = .lowering;
    looks = 0;

    while (state == .lowering and looks < 500) : (looks += 1) {
        try io.sleep(.fromMilliseconds(10), .awake);
        state = try lowering.look(io);
    }

    try std.testing.expectEqual(State.failed, state);
    try std.testing.expectEqualStrings("broken", lowering.failed());
}
