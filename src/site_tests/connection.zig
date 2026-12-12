//! The browser's DevTools socket on this computer: whole text messages out and in. Reading
//! waits no longer than asked, so whoever reads also keeps its own time.

const std = @import("std");

/// A whole page's picture, base64, is the largest message there is.
const message_bytes_max: u32 = 128 << 20;
const read_bytes: u32 = 256 << 10;

pub const Error = error{
    BrowserRefused,
    BrowserClosed,
};

pub const Connection = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    stream: std.Io.net.Stream,
    write_buffer: []u8,
    /// What came and was not taken yet, from `taken`.
    came: std.ArrayList(u8) = .empty,
    taken: usize = 0,
    /// A message's earlier fragments.
    parts: std.ArrayList(u8) = .empty,

    pub fn open(io: std.Io, gpa: std.mem.Allocator, port: u16, path: []const u8) !Connection {
        std.debug.assert(port > 0);
        std.debug.assert(path.len > 0 and path[0] == '/');

        const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
        const stream = try address.connect(io, .{
            .mode = .stream,
        });
        errdefer stream.close(io);

        var connection: Connection = .{
            .io = io,
            .gpa = gpa,
            .stream = stream,
            .write_buffer = try gpa.alloc(u8, 64 << 10),
        };
        errdefer connection.free();

        try connection.greet(port, path);

        return connection;
    }

    pub fn close(connection: *Connection) void {
        connection.stream.close(connection.io);
        connection.free();
        connection.* = undefined;
    }

    fn free(connection: *Connection) void {
        connection.gpa.free(connection.write_buffer);
        connection.came.deinit(connection.gpa);
        connection.parts.deinit(connection.gpa);
    }

    fn greet(connection: *Connection, port: u16, path: []const u8) !void {
        std.debug.assert(connection.came.items.len == 0);

        var writer = connection.stream.writer(connection.io, connection.write_buffer);

        try writer.interface.print("GET {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n" ++
            "Upgrade: websocket\r\nConnection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: cHVibHIgc2l0ZSB0ZXN0cw==\r\nSec-WebSocket-Version: 13\r\n\r\n", .{
            path,
            port,
        });
        try writer.interface.flush();

        while (true) {
            if (std.mem.indexOf(u8, connection.came.items, "\r\n\r\n")) |end| {
                if (std.mem.indexOf(u8, connection.came.items[0..end], " 101 ") == null) {
                    return error.BrowserRefused;
                }

                connection.taken = end + 4;
                return;
            }

            if (!try connection.more(10_000)) {
                return error.BrowserRefused;
            }
        }
    }

    pub fn send(connection: *Connection, text: []const u8) !void {
        std.debug.assert(text.len > 0);
        std.debug.assert(text.len < message_bytes_max);

        var writer = connection.stream.writer(connection.io, connection.write_buffer);
        const out = &writer.interface;

        try out.writeByte(0x81);

        if (text.len < 126) {
            try out.writeByte(0x80 | @as(u8, @intCast(text.len)));
        } else if (text.len <= 0xffff) {
            try out.writeByte(0x80 | 126);
            try out.writeInt(u16, @intCast(text.len), .big);
        } else {
            try out.writeByte(0x80 | 127);
            try out.writeInt(u64, text.len, .big);
        }

        // Masked with zeroes: as the protocol asks, each byte as it is.
        try out.writeAll(&.{ 0, 0, 0, 0 });
        try out.writeAll(text);
        try out.flush();
    }

    /// The next whole message, valid until the next call; null when none came in `wait_ms`
    /// (forever when null).
    pub fn receive(connection: *Connection, wait_ms: ?u32) !?[]const u8 {
        std.debug.assert(connection.taken <= connection.came.items.len);

        while (true) {
            if (try connection.frame()) |message| {
                return message;
            }

            if (!try connection.more(wait_ms)) {
                return null;
            }
        }
    }

    /// A whole message among the bytes that came, if there is one.
    fn frame(connection: *Connection) !?[]const u8 {
        std.debug.assert(connection.parts.items.len <= message_bytes_max);

        while (true) {
            const left = connection.came.items[connection.taken..];

            if (left.len < 2) {
                return null;
            }

            const final = left[0] & 0x80 != 0;
            const opcode = left[0] & 0x0f;
            const short = left[1] & 0x7f;
            const head: u32 = switch (short) {
                126 => 4,
                127 => 10,
                else => 2,
            };

            if (left.len < head) {
                return null;
            }

            const len: u64 = switch (short) {
                126 => std.mem.readInt(u16, left[2..4], .big),
                127 => std.mem.readInt(u64, left[2..10], .big),
                else => short,
            };

            if (left[1] & 0x80 != 0 or len + connection.parts.items.len > message_bytes_max) {
                return error.BrowserRefused;
            }

            if (left.len < head + len) {
                return null;
            }

            const body = left[head..][0..@intCast(len)];

            connection.taken += head + body.len;

            switch (opcode) {
                0x8 => return error.BrowserClosed,
                // A ping's or a pong's bytes are no message.
                0x9, 0xa => continue,
                else => {},
            }

            if (final and connection.parts.items.len == 0) {
                return body;
            }

            if (opcode != 0) {
                connection.parts.clearRetainingCapacity();
            }

            try connection.parts.appendSlice(connection.gpa, body);

            if (final) {
                defer connection.parts.items.len = 0;

                return connection.parts.items;
            }
        }
    }

    /// Reads what the socket has; false when nothing came in time.
    fn more(connection: *Connection, wait_ms: ?u32) !bool {
        std.debug.assert(connection.taken <= connection.came.items.len);

        var waited = [_]std.posix.pollfd{.{
            .fd = connection.stream.socket.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const limit: i32 = if (wait_ms) |ms| @intCast(@min(ms, std.math.maxInt(i32))) else -1;

        if (try std.posix.poll(&waited, limit) == 0) {
            return false;
        }

        // What was taken makes room before anything new comes in.
        if (connection.taken > 0) {
            const left = connection.came.items[connection.taken..];

            std.mem.copyForwards(u8, connection.came.items[0..left.len], left);
            connection.came.items.len = left.len;
            connection.taken = 0;
        }

        try connection.came.ensureUnusedCapacity(connection.gpa, read_bytes);

        const count = try std.posix.read(
            connection.stream.socket.handle,
            connection.came.unusedCapacitySlice(),
        );

        if (count == 0) {
            return error.BrowserClosed;
        }

        connection.came.items.len += count;

        return true;
    }
};
