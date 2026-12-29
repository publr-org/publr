//! A command's answer for a caller elsewhere (`/api/cli`, `/mcp`), whatever its size: written
//! as the JSON it goes out as into a file beside the database that is removed at once, open
//! only here, and sent from disk a piece at a time (`send_file`). The request's memory holds
//! none of it: `media read` of a large picture answers megabytes. The command writes its
//! output into the JSON string directly (`text`), escaped as it goes. Where no file can be
//! made the caller keeps the output in memory, as before.

const std = @import("std");
const http = @import("../lib/http.zig");
const spill = @import("operator/spill.zig");

const buffer_bytes: u32 = 64 << 10;
const escaped_bytes: u32 = 16 << 10;
/// What `std.Io.Writer` counts in.
const Count = usize;

pub const AnswerFile = struct {
    io: std.Io,
    file: std.Io.File,
    file_writer: std.Io.File.Writer,
    escaping: Escaping,

    /// The file made beside `db_path`, gone from its folder at once, `head` written first
    /// (the JSON up to the opening quote of the text). Null where none can be made.
    pub fn open(
        answer: *AnswerFile,
        io: std.Io,
        arena: std.mem.Allocator,
        db_path: []const u8,
        head: []const u8,
    ) error{OutOfMemory}!bool {
        std.debug.assert(db_path.len > 0);
        std.debug.assert(std.mem.endsWith(u8, head, "\""));

        const path = try spill.path_of(io, arena, db_path);
        const buffer = try arena.alloc(u8, buffer_bytes);
        const escaped = try arena.alloc(u8, escaped_bytes);
        const cwd = std.Io.Dir.cwd();
        const made = cwd.createFile(io, path, .{
            .read = true,
            .permissions = .fromMode(0o600),
            .exclusive = true,
        });
        // Dropped error: with no file, the caller keeps the answer in memory, as before.
        const file = made catch |err| {
            std.log.info("{s}: {t}; the answer stays in memory", .{ path, err });
            return false;
        };

        // Dropped error: a file still named is removed by the next sweep (`spill.sweep`).
        cwd.deleteFile(io, path) catch |err| {
            std.log.info("{s}: {t}; swept later", .{ path, err });
        };

        answer.* = .{
            .io = io,
            .file = file,
            .file_writer = file.writer(io, buffer),
            .escaping = undefined,
        };
        answer.escaping = .{
            .inner = &answer.file_writer.interface,
            .interface = .{
                .vtable = &.{
                    .drain = Escaping.drain,
                },
                .buffer = escaped,
            },
        };

        // Dropped error: a disk that refuses the head leaves the answer in memory, as above.
        answer.file_writer.interface.writeAll(head) catch {
            answer.discard();
            return false;
        };

        return true;
    }

    /// Where the text goes: escaped into the JSON string as it is written.
    pub fn text(answer: *AnswerFile) *std.Io.Writer {
        std.debug.assert(answer.escaping.inner == &answer.file_writer.interface);
        std.debug.assert(answer.escaping.interface.buffer.len == escaped_bytes);

        return &answer.escaping.interface;
    }

    /// The text ended, then `tail` (the JSON after the closing quote), and the whole sent as
    /// the response's body: the response owns the file from here on. False when the disk
    /// would not take it: the file is closed, and the caller answers another way.
    pub fn send(answer: *AnswerFile, response: *http.Response, tail: []const u8) http.Error!bool {
        std.debug.assert(tail.len > 0);
        std.debug.assert(response.file == null);

        // Dropped error: said in the log; the caller answers that the answer did not go out.
        const size = answer.finish(tail) catch |err| {
            std.log.warn("an answer file: {t}", .{err});
            answer.discard();
            return false;
        };

        try response.send_file(.ok, "application/json", .{
            .handle = answer.file.handle,
            .len = size,
        });

        return true;
    }

    fn finish(answer: *AnswerFile, tail: []const u8) !u64 {
        std.debug.assert(tail.len > 0);
        std.debug.assert(answer.escaping.inner == &answer.file_writer.interface);

        try answer.escaping.interface.flush();

        const out = &answer.file_writer.interface;

        try out.writeByte('"');
        try out.writeAll(tail);
        try out.flush();

        const stat = try answer.file.stat(answer.io);

        return stat.size;
    }

    /// The file closed, when the answer goes out another way after all.
    pub fn discard(answer: *AnswerFile) void {
        std.debug.assert(answer.escaping.inner == &answer.file_writer.interface);
        std.debug.assert(answer.escaping.interface.buffer.len == escaped_bytes);

        answer.file.close(answer.io);
    }
};

/// A writer that writes JSON string characters: every quote, backslash and control
/// character escaped, the rest as it is.
const Escaping = struct {
    interface: std.Io.Writer,
    inner: *std.Io.Writer,

    fn drain(
        writer: *std.Io.Writer,
        data: []const []const u8,
        splat: Count,
    ) std.Io.Writer.Error!Count {
        const escaping: *Escaping = @fieldParentPtr("interface", writer);

        std.debug.assert(data.len > 0);
        std.debug.assert(escaping.inner != writer);

        try escape(escaping.inner, writer.buffered());
        writer.end = 0;

        var written: Count = 0;

        for (data[0 .. data.len - 1]) |piece| {
            try escape(escaping.inner, piece);
            written += piece.len;
        }

        const last = data[data.len - 1];

        for (0..splat) |_| {
            try escape(escaping.inner, last);
        }

        return written + last.len * splat;
    }

    fn escape(inner: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
        std.debug.assert(bytes.len <= std.math.maxInt(u32));
        std.debug.assert(inner.buffer.len > 0);

        try std.json.Stringify.encodeJsonStringChars(bytes, .{}, inner);
    }
};

test "text written in pieces comes out as one JSON string, escaped" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const db_path = try std.fs.path.join(arena, &.{ root, "publr.db" });
    var answer: AnswerFile = undefined;

    try std.testing.expect(try answer.open(std.testing.io, arena, db_path, "{\"out\":\""));

    const writer = answer.text();

    try writer.writeAll("line \"one\"\n");
    try writer.splatByteAll('x', 20_000);
    try writer.print("{d}\\", .{7});

    var response: http.Response = .{
        .arena = arena,
    };

    try std.testing.expect(try answer.send(&response, ",\"code\":0}"));

    const body = response.file.?;
    const file: std.Io.File = .{
        .handle = body.handle,
        .flags = .{
            .nonblocking = false,
        },
    };
    defer file.close(std.testing.io);

    const bytes = try arena.alloc(u8, @intCast(body.len));
    _ = try file.readPositionalAll(std.testing.io, bytes, 0);

    const Parsed = struct {
        out: []const u8,
        code: u8,
    };
    const parsed = try std.json.parseFromSliceLeaky(Parsed, arena, bytes, .{});

    try std.testing.expectEqual(@as(usize, 11 + 20_000 + 2), parsed.out.len);
    try std.testing.expect(std.mem.endsWith(u8, parsed.out, "7\\"));
    try std.testing.expectEqual(@as(u8, 0), parsed.code);

    // Gone from its folder: only the open file holds it.
    var dir = try std.Io.Dir.cwd().openDir(std.testing.io, root, .{
        .iterate = true,
    });
    defer dir.close(std.testing.io);

    var walk = dir.iterate();

    try std.testing.expect(try walk.next(std.testing.io) == null);
}
