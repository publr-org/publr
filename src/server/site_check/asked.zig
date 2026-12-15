//! The pages and islands the new release could not draw, asked of a release from before
//! `site check` (0.11), which cannot say for itself: it serves a copy of its own, offline,
//! and each is asked for once by a visitor who is not signed in. One it cannot answer either
//! (500 and up) was broken already, so the move is not what breaks it.

const std = @import("std");
const model = @import("../../model.zig");
const pages_compared = @import("pages_compared.zig");

const check = model.site_check;

/// How long one page may take to answer before it counts as not known.
const answer_limit_ms: u32 = 30 * 1000;
const head_bytes_max: u32 = 16 << 10;

/// Those of `problems` that `side` cannot answer either.
pub fn broken_there(
    init: std.process.Init,
    side: pages_compared.Side,
    problems: []const check.Problem,
) ![]const check.Problem {
    std.debug.assert(problems.len <= check.problems_max);

    const arena = init.arena.allocator();
    var there: std.ArrayList(check.Problem) = .empty;

    if (!any_asked(problems)) {
        return there.items;
    }

    const ports = try pages_compared.free_ports(init.io);
    var serving: pages_compared.Serving = try .start(init, side, ports[0]);
    defer serving.stop();

    try serving.ready();

    for (problems) |problem| {
        if (problem.kind != .page or problem.visit.len == 0) {
            continue;
        }

        // Dropped error: a page that cannot be asked for, or does not answer in time, says
        // nothing about the release before; it stays the move's doing.
        const status = status_of(init.io, ports[0], problem.visit) catch |err| {
            std.log.warn("asking {s} for {s}: {t}", .{ side.name, problem.visit, err });
            continue;
        };

        if (status >= 500) {
            try there.append(arena, problem);
        }
    }

    return there.items;
}

fn any_asked(problems: []const check.Problem) bool {
    std.debug.assert(problems.len <= check.problems_max);

    for (problems) |problem| {
        if (problem.kind == .page and problem.visit.len > 0) {
            return true;
        }
    }

    return false;
}

/// The status the release on `port` answers `path` with.
fn status_of(io: std.Io, port: u16, path: []const u8) !u16 {
    std.debug.assert(port > 0);
    std.debug.assert(path.len > 0 and path[0] == '/');

    const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    const stream = try address.connect(io, .{
        .mode = .stream,
    });
    defer stream.close(io);

    var out: [2048]u8 = undefined;
    var writer = stream.writer(io, &out);

    try writer.interface.print("GET {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n" ++
        "Connection: close\r\n\r\n", .{
        path,
        port,
    });
    try writer.interface.flush();

    var came: [head_bytes_max]u8 = undefined;
    var count: usize = 0;

    while (std.mem.indexOf(u8, came[0..count], "\r\n") == null) {
        if (count == came.len) {
            return error.HeadTooLong;
        }

        var waited = [_]std.posix.pollfd{.{
            .fd = stream.socket.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};

        if (try std.posix.poll(&waited, answer_limit_ms) == 0) {
            return error.Timeout;
        }

        const read = try std.posix.read(stream.socket.handle, came[count..]);

        if (read == 0) {
            return error.ConnectionClosed;
        }

        count += read;
    }

    return parse_status(came[0..count]) orelse error.NotHttp;
}

/// The status in `HTTP/1.1 500 Internal Server Error`; null when it is not one.
fn parse_status(head: []const u8) ?u16 {
    std.debug.assert(head.len <= head_bytes_max);

    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse head.len;
    const line = head[0..line_end];

    if (!std.mem.startsWith(u8, line, "HTTP/1.") or line.len < "HTTP/1.1 200".len) {
        return null;
    }

    const number = line["HTTP/1.1 ".len..][0..3];

    // Dropped error: what is no number is no answer.
    return std.fmt.parseInt(u16, number, 10) catch null;
}

test "an answer's status is read from its first line" {
    try std.testing.expectEqual(500, parse_status("HTTP/1.1 500 Internal Server Error\r\n").?);
    try std.testing.expectEqual(200, parse_status("HTTP/1.0 200 OK\r\nContent-Length: 0").?);
    try std.testing.expect(parse_status("SSH-2.0\r\n") == null);
    try std.testing.expect(parse_status("HTTP/1.1 xyz\r\n") == null);
}

test "only pages with an address are asked for" {
    const islands: check.Problem = .{
        .kind = .page,
        .where = "www:dynamic/cart.dynamic.publr",
        .why = "Refused",
        .visit = "/_islands/cart",
    };
    const plugin: check.Problem = .{
        .kind = .plugin,
        .where = "orders",
        .why = "Load",
    };
    const nowhere: check.Problem = .{
        .kind = .page,
        .where = "shop:/",
        .why = "Refused",
    };

    try std.testing.expect(any_asked(&.{ plugin, islands }));
    try std.testing.expect(!any_asked(&.{ plugin, nowhere }));
}
