//! A media file larger than one response (the native server's is 2 MiB) is served whole,
//! byte for byte: it goes out from disk a piece at a time.
const std = @import("std");

/// Where `media sync` finds it, and the address it is served at: a path that is a key.
pub const key = "large.txt";
const bytes_len: u32 = 3 << 20;
const line_bytes: u32 = 64;

/// The file's bytes: numbered lines, so a piece out of place shows.
fn content(arena: std.mem.Allocator) ![]u8 {
    std.debug.assert(bytes_len % line_bytes == 0);
    std.debug.assert(line_bytes > 16);

    const bytes = try arena.alloc(u8, bytes_len);
    var line: u32 = 0;

    while (line < bytes_len / line_bytes) : (line += 1) {
        const at = bytes[line * line_bytes ..][0..line_bytes];

        @memset(at, '.');
        _ = std.fmt.bufPrint(at, "line {d:0>8}", .{line}) catch unreachable;
        at[line_bytes - 1] = '\n';
    }

    return bytes;
}

/// Puts the file in the site's media folder, for `media sync` to take in.
pub fn put(init: std.process.Init, work_dir: []const u8) !void {
    std.debug.assert(work_dir.len > 0);
    std.debug.assert(std.mem.indexOfScalar(u8, key, '/') == null);

    const arena = init.arena.allocator();
    const path = try std.fs.path.join(arena, &.{ work_dir, "data", "media", key });

    try std.Io.Dir.cwd().writeFile(init.io, .{
        .sub_path = path,
        .data = try content(arena),
    });
}

/// `GET /media/large.txt` answers the whole file, the same bytes.
pub fn expect_whole(init: std.process.Init, port: u16) !void {
    std.debug.assert(port > 0);
    std.debug.assert(bytes_len > 2 << 20);

    const arena = init.arena.allocator();
    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    const stream = try address.connect(init.io, .{
        .mode = .stream,
        .protocol = .tcp,
    });
    defer stream.close(init.io);

    var write_buffer: [256]u8 = undefined;
    var writer = stream.writer(init.io, &write_buffer);
    try writer.interface.writeAll("GET /media/" ++ key ++ " HTTP/1.1\r\nHost: smoke\r\n" ++
        "Connection: close\r\n\r\n");
    try writer.interface.flush();

    var read_buffer: [64 << 10]u8 = undefined;
    var reader = stream.reader(init.io, &read_buffer);
    const received = try arena.alloc(u8, bytes_len + (64 << 10));
    const len = try reader.interface.readSliceShort(received);
    const answer = received[0..len];
    const head_end = std.mem.indexOf(u8, answer, "\r\n\r\n") orelse len;
    const body = answer[@min(len, head_end + 4)..];
    const expected = try content(arena);
    const ok = std.mem.startsWith(u8, answer, "HTTP/1.1 200");
    const whole = ok and std.mem.eql(u8, body, expected);

    if (!whole) {
        std.debug.print("smoke: serve: /media/{s} not whole: {d} bytes, {s}\n", .{
            key,
            body.len,
            answer[0..@min(len, 200)],
        });
        return error.SmokeFailed;
    }
}
