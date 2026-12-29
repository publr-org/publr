//! Files sealed in a site vault, opened as they are sent (`Response.send_pieces`): each
//! 64 KiB piece is read from disk and opened only once the one before it has gone, so a
//! sealed file of any size costs one reader here, never the whole file. The readers and
//! their buffers are made once, at start; past `readers_max` files at once a sealed file
//! waits for one (`take` answers null).
const std = @import("std");
const builtin = @import("builtin");
const http = @import("../lib/http.zig");
const sealed_file = @import("../model/sealed_file.zig");

/// Sealed files opened at once; none in the browser build, whose files are read whole.
pub const readers_max: u32 = if (builtin.cpu.arch.isWasm()) 0 else 16;
const sealed_piece_bytes: u32 = sealed_file.piece_bytes + sealed_file.tag_bytes;
/// What one reader keeps: a piece as it is on disk, and the same piece opened.
pub const reader_bytes: u32 = sealed_piece_bytes + sealed_file.piece_bytes;
/// The memory every reader together keeps.
pub const bytes: u32 = @max(1, readers_max * reader_bytes);

/// A file sealed in a vault, open for reading, its key in hand.
pub const Opening = struct {
    handle: std.Io.File.Handle,
    head: sealed_file.Head,
    file_key: sealed_file.Key,
};

pub const Pool = struct {
    io: std.Io,
    readers: [readers_max]Reader,

    /// The pool, its readers' buffers in `buffer` (`bytes` long).
    pub fn init(pool: *Pool, io: std.Io, buffer: []u8) void {
        std.debug.assert(buffer.len == bytes);
        std.debug.assert(readers_max * reader_bytes <= buffer.len);

        pool.io = io;

        for (&pool.readers, 0..) |*reader, index| {
            const own = buffer[index * reader_bytes ..][0..reader_bytes];

            reader.* = .{
                .pool = pool,
                .sealed = own[0..sealed_piece_bytes],
                .plain = own[sealed_piece_bytes..],
            };
        }
    }

    /// A reader for `opening`, as a body made a piece at a time; null when every reader
    /// is sending a file, and nothing was taken (the caller still owns the file).
    pub fn take(pool: *Pool, opening: Opening) ?http.PieceBody {
        std.debug.assert(opening.head.size > 0);
        std.debug.assert(opening.head.body_at >= sealed_file.head_bytes);

        for (&pool.readers) |*reader| {
            if (!reader.busy) {
                reader.start(opening);

                return .{
                    .context = reader,
                    .len = opening.head.size,
                    .fill = &Reader.fill,
                    .release = &Reader.release,
                };
            }
        }

        return null;
    }

    /// How many readers are sending a file now.
    pub fn busy(pool: *const Pool) u32 {
        std.debug.assert(pool.readers.len == readers_max);

        var count: u32 = 0;

        for (&pool.readers) |*reader| {
            count += @intFromBool(reader.busy);
        }

        return count;
    }
};

const Reader = struct {
    pool: *Pool,
    sealed: []u8,
    plain: []u8,
    busy: bool = false,
    handle: std.Io.File.Handle = undefined,
    head: sealed_file.Head = undefined,
    file_key: sealed_file.Key = undefined,
    /// The next piece to read, from 1.
    index: u64 = 1,
    /// The opened piece in `plain`, and how much of it went out.
    plain_len: u32 = 0,
    plain_sent: u32 = 0,

    fn start(reader: *Reader, opening: Opening) void {
        std.debug.assert(!reader.busy);
        std.debug.assert(reader.plain.len == sealed_file.piece_bytes);

        reader.busy = true;
        reader.handle = opening.handle;
        reader.head = opening.head;
        reader.file_key = opening.file_key;
        reader.index = 1;
        reader.plain_len = 0;
        reader.plain_sent = 0;
    }

    fn fill(context: *anyopaque, buffer: []u8) ?u32 {
        const reader: *Reader = @ptrCast(@alignCast(context));

        std.debug.assert(reader.busy);
        std.debug.assert(buffer.len > 0);

        if (reader.plain_sent == reader.plain_len) {
            // Dropped error: halfway through a body nothing more can be answered; it is cut
            // short and the connection closes. Nothing here allocates.
            reader.next() catch |err| {
                // A test cutting a changed file short says nothing on stderr.
                if (!builtin.is_test) {
                    std.log.warn("a sealed file stopped opening: {t}", .{err});
                }

                return null;
            };
        }

        const rest = reader.plain[reader.plain_sent..reader.plain_len];
        const len: u32 = @intCast(@min(rest.len, buffer.len));

        @memcpy(buffer[0..len], rest[0..len]);
        reader.plain_sent += len;

        return len;
    }

    /// The next piece, read and opened; a piece that does not open (changed, cut short) or
    /// cannot be read ends the body.
    fn next(reader: *Reader) !void {
        std.debug.assert(reader.plain_sent == reader.plain_len);
        std.debug.assert((reader.index - 1) * sealed_file.piece_bytes < reader.head.size);

        const piece = sealed_file.piece_of(reader.head, reader.index);
        const sealed = reader.sealed[0 .. piece.len + sealed_file.tag_bytes];
        const file = file_of(reader.handle);
        const read = try file.readPositionalAll(reader.pool.io, sealed, piece.at);

        if (read != sealed.len) {
            return error.CutShort;
        }

        const plain = reader.plain[0..piece.len];

        try sealed_file.open_piece(plain, sealed, reader.file_key, reader.index, piece.last);

        reader.index += 1;
        reader.plain_len = piece.len;
        reader.plain_sent = 0;
    }

    fn release(context: *anyopaque) void {
        const reader: *Reader = @ptrCast(@alignCast(context));

        std.debug.assert(reader.busy);
        std.debug.assert(reader.plain_sent <= reader.plain_len);

        file_of(reader.handle).close(reader.pool.io);
        std.crypto.secureZero(u8, &reader.file_key);
        std.crypto.secureZero(u8, reader.plain);
        reader.busy = false;
    }
};

fn file_of(handle: std.Io.File.Handle) std.Io.File {
    return .{
        .handle = handle,
        .flags = .{
            .nonblocking = false,
        },
    };
}

/// Opens the sealed file `handle` (`total` bytes) with `vault_key`: its head read and its
/// key unwrapped. error.Sealed when it is not a sealed file that key opens.
pub fn opening_of(
    io: std.Io,
    handle: std.Io.File.Handle,
    total: u64,
    vault_key: sealed_file.Key,
) !Opening {
    std.debug.assert(sealed_file.head_bytes > 0);
    std.debug.assert(total <= std.math.maxInt(i64));

    var first: [sealed_file.head_bytes]u8 = undefined;
    const read = try file_of(handle).readPositionalAll(io, &first, 0);

    if (read != first.len) {
        return error.Sealed;
    }

    const head = sealed_file.head_from(&first, total) orelse return error.Sealed;
    const file_key = try sealed_file.file_key_of(vault_key, &first);

    // No piece of an empty file is ever sent, so its tag is checked here: a file cut right
    // after its head is not one.
    if (head.size == 0) {
        var tag: [sealed_file.tag_bytes]u8 = undefined;
        const tag_read = try file_of(handle).readPositionalAll(io, &tag, head.body_at);

        if (tag_read != tag.len) {
            return error.Sealed;
        }

        try sealed_file.open_piece(&.{}, &tag, file_key, 1, true);
    }

    return .{
        .handle = handle,
        .head = head,
        .file_key = file_key,
    };
}

test "a sealed file goes out opened, a piece at a time, byte for byte; a changed one stops" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const key: sealed_file.Key = @splat(3);
    const plain = try allocator.alloc(u8, 3 * sealed_file.piece_bytes + 100);
    defer allocator.free(plain);

    for (plain, 0..) |*byte, index| {
        byte.* = @truncate(index *% 31);
    }

    const sealed = try sealed_file.seal(allocator, io, key, "{\"name\":\"a.pdf\"}", plain);
    defer allocator.free(sealed);

    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.writeFile(io, .{
        .sub_path = "a.sealed",
        .data = sealed,
    });

    const buffer = try allocator.alloc(u8, bytes);
    defer allocator.free(buffer);
    const pool = try allocator.create(Pool);
    defer allocator.destroy(pool);
    pool.init(io, buffer);

    const file = try temporary.dir.openFile(io, "a.sealed", .{});
    const body = pool.take(try opening_of(io, file.handle, sealed.len, key)).?;
    const out = try allocator.alloc(u8, plain.len);
    defer allocator.free(out);
    var made: usize = 0;

    while (made < out.len) {
        // A head buffer at a time, as the server asks.
        const room = out[made..][0..@min(16 << 10, out.len - made)];
        made += body.fill(body.context, room).?;
    }

    try std.testing.expectEqual(@as(u64, plain.len), body.len);
    try std.testing.expectEqualSlices(u8, plain, out);
    try std.testing.expectEqual(@as(u32, 1), pool.busy());
    body.release(body.context);
    try std.testing.expectEqual(@as(u32, 0), pool.busy());

    const other: sealed_file.Key = @splat(4);
    const reopened = try temporary.dir.openFile(io, "a.sealed", .{});
    defer reopened.close(io);

    try std.testing.expectError(error.Sealed, opening_of(io, reopened.handle, sealed.len, other));

    // A byte changed in the second piece: the first goes out, then the body stops.
    sealed[@intCast(sealed_file.piece_of(sealed_file.head_of(sealed).?, 2).at)] ^= 1;
    try temporary.dir.writeFile(io, .{
        .sub_path = "a.sealed",
        .data = sealed,
    });

    const changed = try temporary.dir.openFile(io, "a.sealed", .{});
    const cut = pool.take(try opening_of(io, changed.handle, sealed.len, key)).?;
    defer cut.release(cut.context);
    var first_piece: [sealed_file.piece_bytes]u8 = undefined;

    const whole_piece: ?u32 = sealed_file.piece_bytes;

    try std.testing.expectEqual(whole_piece, cut.fill(cut.context, &first_piece));
    try std.testing.expectEqual(@as(?u32, null), cut.fill(cut.context, &first_piece));
}

test "past every reader, a sealed file is not taken" {
    const allocator = std.testing.allocator;
    const buffer = try allocator.alloc(u8, bytes);
    defer allocator.free(buffer);
    const pool = try allocator.create(Pool);
    defer allocator.destroy(pool);
    pool.init(std.testing.io, buffer);

    const opening: Opening = .{
        .handle = undefined,
        .head = .{
            .holder = @splat(0),
            .meta_len = 0,
            .size = 1,
            .body_at = sealed_file.head_bytes,
        },
        .file_key = @splat(0),
    };

    for (&pool.readers) |*reader| {
        reader.busy = true;
    }

    try std.testing.expect(pool.take(opening) == null);

    for (&pool.readers) |*reader| {
        reader.busy = false;
    }

    try std.testing.expect(pool.take(opening) != null);
    try std.testing.expectEqual(@as(u32, 1), pool.busy());
    pool.readers[0].busy = false;
}
