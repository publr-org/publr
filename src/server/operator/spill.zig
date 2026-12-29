//! What a command run by the server writes out goes to a file beside the database, never
//! into the request's memory: `record query` over thousands of records answers more than
//! the request holds. The command line beside the server writes the file out and removes it.
//! Where no file can be made, the output stays in the request's memory, as long as it fits.

const std = @import("std");
const wall_clock_ms = @import("../../publr/extend/clock.zig").wall_clock_ms;

/// The answer file's name starts with this, then the database's name and a random part.
pub const prefix = "publr-answer-";
const random_bytes: u32 = 8;
const name_len_max: u32 = 255;
const buffer_bytes: u32 = 64 << 10;

pub const Out = struct {
    io: std.Io,
    memory: std.Io.Writer.Allocating,
    /// Where the output goes, once `open` made it; empty while it stays in `memory`.
    path: []const u8 = "",
    file: ?std.Io.File = null,
    file_writer: std.Io.File.Writer = undefined,

    pub fn init(io: std.Io, arena: std.mem.Allocator) Out {
        std.debug.assert(buffer_bytes > 0);
        std.debug.assert(random_bytes > 0);

        return .{
            .io = io,
            .memory = .init(arena),
        };
    }

    /// The file made beside `db_path`; where it cannot be, the output stays in memory.
    pub fn open(out: *Out, arena: std.mem.Allocator, db_path: []const u8) error{OutOfMemory}!void {
        std.debug.assert(out.file == null);
        std.debug.assert(db_path.len > 0);

        _ = sweep(out.io, db_path, wall_clock_ms(out.io));

        const path = try path_of(out.io, arena, db_path);
        const buffer = try arena.alloc(u8, buffer_bytes);
        const made = std.Io.Dir.cwd().createFile(out.io, path, .{
            .permissions = .fromMode(0o600),
            .exclusive = true,
        });
        // Dropped error: with no file, the output stays in memory, as long as it fits.
        const file = made catch |err| {
            std.log.info("{s}: {t}; the output stays in memory", .{ path, err });
            return;
        };

        out.path = path;
        out.file = file;
        out.file_writer = file.writer(out.io, buffer);
    }

    pub fn writer(out: *Out) *std.Io.Writer {
        std.debug.assert(out.file != null or out.path.len == 0);

        return if (out.file != null) &out.file_writer.interface else &out.memory.writer;
    }

    /// The file's name, written out and closed; empty when the output is in `memory`. A
    /// failed write keeps the file open: `discard` closes and removes it.
    pub fn finish(out: *Out) std.Io.Writer.Error![]const u8 {
        std.debug.assert(out.file != null or out.path.len == 0);

        const file = out.file orelse return "";

        try out.file_writer.interface.flush();
        file.close(out.io);
        out.file = null;

        return std.fs.path.basename(out.path);
    }

    /// The file closed and removed, when the answer does not name it after all.
    pub fn discard(out: *Out) void {
        std.debug.assert(out.file == null or out.path.len > 0);

        if (out.file) |file| {
            file.close(out.io);
            out.file = null;
        }

        if (out.path.len == 0) {
            return;
        }

        // Dropped error: a file left behind is said in the log; the answer goes on.
        std.Io.Dir.cwd().deleteFile(out.io, out.path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => std.log.warn("{s}: {t}", .{ out.path, err }),
        };
    }
};

/// Answer files beside `db_path` older than this are left from a command that never read
/// its answer (it was stopped): `sweep` removes them. A command reads its own at once.
pub const left_after_ms: i64 = 10 * 60 * 1000;
const swept_max: u32 = 1 << 16;

/// The answer files beside `db_path` made more than `left_after_ms` before `now_ms`, removed;
/// how many. Run when the server starts and as each command's file is made.
pub fn sweep(io: std.Io, db_path: []const u8, now_ms: i64) u32 {
    std.debug.assert(db_path.len > 0);
    std.debug.assert(now_ms >= 0);

    var name_buffer: [name_len_max]u8 = undefined;
    const named = std.fmt.bufPrint(&name_buffer, "{s}{s}-", .{
        prefix,
        std.fs.path.basename(db_path),
    });
    // Dropped error: a database name too long for an answer file has none to sweep.
    const own = named catch return 0;
    const folder = std.fs.path.dirname(db_path) orelse ".";
    const opened = std.Io.Dir.cwd().openDir(io, folder, .{
        .iterate = true,
    });
    // Dropped error: a folder that cannot be read has nothing to sweep now; the next one may.
    var dir = opened catch return 0;
    defer dir.close(io);

    var walk = dir.iterate();
    var removed: u32 = 0;
    var seen: u32 = 0;

    while (seen < swept_max) : (seen += 1) {
        // Dropped error: a listing cut short leaves the rest for the next sweep.
        const entry = walk.next(io) catch break orelse break;

        if (entry.kind != .file or !std.mem.startsWith(u8, entry.name, own)) {
            continue;
        }

        removed += @intFromBool(swept(io, dir, entry.name, now_ms));
    }

    return removed;
}

/// Whether the answer file `name` was old and is gone now.
fn swept(io: std.Io, dir: std.Io.Dir, name: []const u8, now_ms: i64) bool {
    std.debug.assert(name.len > prefix.len);
    std.debug.assert(left_after_ms > 0);

    // Dropped error: a file gone or unreadable meanwhile is not one to remove.
    const stat = dir.statFile(io, name, .{}) catch return false;

    if (now_ms - stat.mtime.toMilliseconds() < left_after_ms) {
        return false;
    }

    // Dropped error: one that cannot be removed is said in the log, and tried next time.
    dir.deleteFile(io, name) catch |err| {
        std.log.warn("{s}: {t}", .{ name, err });
        return false;
    };

    return true;
}

/// A new answer file's path beside `db_path`: `<folder>/publr-answer-<db>-<random>`.
pub fn path_of(io: std.Io, arena: std.mem.Allocator, db_path: []const u8) ![]const u8 {
    std.debug.assert(db_path.len > 0);
    std.debug.assert(random_bytes > 0);

    var random: [random_bytes]u8 = undefined;

    io.random(&random);

    const hex = std.fmt.bytesToHex(random, .lower);
    const folder = std.fs.path.dirname(db_path) orelse ".";
    const name = try std.fmt.allocPrint(arena, "{s}{s}-{s}", .{
        prefix,
        std.fs.path.basename(db_path),
        &hex,
    });

    return std.fs.path.join(arena, &.{ folder, name });
}

/// The answer file the server named, written onto `out` and removed. A name that is not an
/// answer file's is refused: the command line only ever reads one beside the database.
pub fn print(
    io: std.Io,
    arena: std.mem.Allocator,
    db_path: []const u8,
    name: []const u8,
    out: *std.Io.Writer,
) !void {
    std.debug.assert(db_path.len > 0);
    std.debug.assert(name.len > 0);

    const named = std.mem.startsWith(u8, name, prefix) and name.len <= name_len_max and
        std.mem.indexOfAny(u8, name, "/\\") == null;

    if (!named) {
        return error.Invalid;
    }

    const folder = std.fs.path.dirname(db_path) orelse ".";
    const path = try std.fs.path.join(arena, &.{ folder, name });
    const cwd = std.Io.Dir.cwd();
    const file = try cwd.openFile(io, path, .{});

    // Dropped error: a file left behind is said in the log; its output was written.
    defer cwd.deleteFile(io, path) catch |err| {
        std.log.warn("{s}: {t}", .{ path, err });
    };
    defer file.close(io);

    var buffer: [buffer_bytes]u8 = undefined;
    var reader = file.reader(io, &buffer);

    // Copied through the buffer, never `streamRemaining`: with a socket as the output, as Node
    // starts a program on macOS, it has the kernel send the file and then fails an assertion.
    while (true) {
        const part = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => return,
            error.ReadFailed => return reader.err orelse error.ReadFailed,
        };

        try out.writeAll(part);
        reader.interface.toss(part.len);
    }
}

test "answer file: a command's output is written beside the database, read once and removed" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try temporary.dir.realPathFileAlloc(io, ".", arena);
    const db_path = try std.fs.path.join(arena, &.{ root, "publr.db" });

    var out: Out = .init(io, arena);

    try out.open(arena, db_path);

    for (0..100_000) |_| {
        try out.writer().writeAll("0123456789");
    }

    const name = try out.finish();

    try std.testing.expect(std.mem.startsWith(u8, name, prefix ++ "publr.db-"));
    try std.testing.expectEqual(@as(usize, 0), out.memory.written().len);

    var printed: std.Io.Writer.Allocating = .init(arena);
    const writing = &printed.writer;

    try print(io, arena, db_path, name, writing);
    try std.testing.expectEqual(@as(usize, 1_000_000), printed.written().len);
    try std.testing.expectError(error.FileNotFound, print(io, arena, db_path, name, writing));
    try std.testing.expectError(error.Invalid, print(io, arena, db_path, "../x", writing));

    // No folder to make it in: the output stays in memory.
    var kept: Out = .init(io, arena);

    try kept.open(arena, try std.fs.path.join(arena, &.{ root, "gone", "publr.db" }));
    try kept.writer().writeAll("{}");
    try std.testing.expectEqualStrings("", try kept.finish());
    try std.testing.expectEqualStrings("{}", kept.memory.written());
}

test "answer file: written whole onto a socket, as Node starts a program with" {
    const builtin = @import("builtin");

    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) {
        return error.SkipZigTest;
    }

    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try temporary.dir.realPathFileAlloc(io, ".", arena);
    const db_path = try std.fs.path.join(arena, &.{ root, "publr.db" });
    const written_bytes = 3 * buffer_bytes + 7;

    var out: Out = .init(io, arena);

    try out.open(arena, db_path);
    try out.writer().splatByteAll('a', written_bytes);

    const name = try out.finish();
    var ends: [2]std.c.fd_t = undefined;

    try std.testing.expectEqual(0, std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &ends));

    const Reading = struct {
        file: std.Io.File,
        count: usize = 0,

        fn run(reading: *@This(), reading_io: std.Io) void {
            std.debug.assert(reading.count == 0);

            var buffer: [4096]u8 = undefined;
            var reader = reading.file.readerStreaming(reading_io, &buffer);

            // Dropped error: a read cut short counts less, which the test refuses.
            reading.count = reader.interface.discardRemaining() catch 0;
        }
    };
    var reading: Reading = .{
        .file = .{
            .handle = ends[0],
            .flags = .{
                .nonblocking = false,
            },
        },
    };
    defer reading.file.close(io);
    const thread = try std.Thread.spawn(.{}, Reading.run, .{ &reading, io });

    {
        defer thread.join();

        const socket: std.Io.File = .{
            .handle = ends[1],
            .flags = .{
                .nonblocking = false,
            },
        };
        defer socket.close(io);
        var buffer: [1024]u8 = undefined;
        var writer = socket.writerStreaming(io, &buffer);

        try print(io, arena, db_path, name, &writer.interface);
        try writer.interface.flush();
    }

    try std.testing.expectEqual(@as(usize, written_bytes), reading.count);
}

test "answer file: one left by a command that never read it is swept once old" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try temporary.dir.realPathFileAlloc(io, ".", arena);
    const db_path = try std.fs.path.join(arena, &.{ root, "publr.db" });

    var out: Out = .init(io, arena);

    try out.open(arena, db_path);
    try out.writer().writeAll("{}");

    const name = try out.finish();
    // Another site's beside it, and a file of this one's that is no answer.
    try temporary.dir.writeFile(io, .{
        .sub_path = prefix ++ "other.db-0011",
        .data = "{}",
    });
    try temporary.dir.writeFile(io, .{
        .sub_path = "publr.db.serve",
        .data = "1",
    });

    const now_ms = wall_clock_ms(io);

    // Fresh: a command may be reading it.
    try std.testing.expectEqual(@as(u32, 0), sweep(io, db_path, now_ms));
    try std.testing.expectEqual(@as(u32, 1), sweep(io, db_path, now_ms + left_after_ms + 1000));
    try std.testing.expectError(error.FileNotFound, temporary.dir.statFile(io, name, .{}));
    _ = try temporary.dir.statFile(io, prefix ++ "other.db-0011", .{});
    _ = try temporary.dir.statFile(io, "publr.db.serve", .{});
}
