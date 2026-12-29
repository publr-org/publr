//! Paths another server on this machine answers (`host.forward`): a request under a prefix a
//! plugin names (`/branches/`), on the site's host or the admin's, is passed to the server
//! on the loopback port the plugin's `port` answers, and that server's answer goes back as
//! it is. The other server serves under the prefix itself (its `--url` carries it), so the
//! path goes on as it came. What goes on: the method, the path and query, every header but
//! the hop-by-hop ones (the client's `Host` kept), `X-Forwarded-For` naming the visitor as
//! this server sees them, and the body, read whole first even where a streamed route
//! (`_actions`, uploads) would take it in pieces. What comes back: the status as it came,
//! every header but the hop-by-hop ones (`Set-Cookie` as many times as it came), and the
//! body.
//!
//! The answer is relayed (`ctx.relay`): the other server's socket joins the loop, and its
//! answer goes on as it arrives, a head buffer at a time as the visitor takes it, so an
//! answer of any size (a branch's 100 MB image) costs one buffer, and the loop answers
//! everyone else while the other server is slow. A request body is at most what this server
//! takes (`request_bytes_max`). An answer the other server cuts off before its head, or that
//! does not say its length, is 502; one cut off later closes the visitor's connection short.
//! WebSockets are not passed on: a request asking to upgrade is 501.
//!
//! Where there is no connection to relay on (an app made by `offline`, as in the tests
//! here), the answer is read whole instead, waiting for it: at most what this server sends
//! (`response_bytes_max`), larger is 502, and a status the server's enum lacks goes back as
//! the nearest of its class (307 as 302, 410 as 400, 504 as 502).
const std = @import("std");
const http = @import("../lib/http.zig");
const route = @import("../sdk/plugin/route.zig");
const limits = @import("../sdk/limits.zig");
const Project = @import("project.zig").Project;
const asked_again = @import("asked_again.zig");

const Request = http.Request;
const Response = http.Response;
const Context = http.Context;

/// What a request carries for this hop alone, never passed on, either way.
const hop_by_hop = [_][]const u8{
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "proxy-connection",
    "te",
    "trailer",
    "transfer-encoding",
    "upgrade",
};
/// What this server writes itself on every answer, so never copied from the other's.
const own_headers = [_][]const u8{ "content-length", "x-content-type-options" };
/// What this server keeps for an answer's head in its write buffer.
const head_room_bytes: u32 = 16 << 10;
/// Room for an answer's head beside its body.
const head_bytes_max: u32 = 64 << 10;

/// The middleware handing the paths of `declared` to their servers; every other request
/// goes on to the routes.
pub fn Forwarding(comptime declared: []const route.DeclaredForward) type {
    return struct {
        pub const count: u32 = declared.len;

        /// The middleware put first on `router`, when any plugin forwards a path.
        pub fn register(router: *http.Router) void {
            std.debug.assert(router.middleware_len < 16);

            if (count > 0) {
                router.use(&middleware);
            }
        }

        pub fn middleware(
            request: *Request,
            response: *Response,
            ctx: *Context,
            next: http.Router.Next,
        ) anyerror!void {
            std.debug.assert(request.path().len > 0);

            const path = request.path();

            inline for (declared) |one| {
                if (std.mem.startsWith(u8, path, one.forward.prefix)) {
                    // A streamed route under the prefix opens before the body is read:
                    // the request comes back here with its body.
                    if (ctx.whole_body()) {
                        return;
                    }

                    return answer(request, response, ctx, one.forward.port);
                }
            }

            return next.run(request, response, ctx);
        }
    };
}

fn answer(
    request: *Request,
    response: *Response,
    ctx: *Context,
    port_of: *const fn (*route.Context, []const u8) anyerror!?u16,
) !void {
    std.debug.assert(ctx.user_data != null);

    if (request.header("upgrade") != null) {
        return response.text(.not_implemented, "Not Implemented");
    }

    const found = port_of(@ptrCast(ctx), request.path()) catch |err| {
        // Its server is starting: asked again in a moment, the loop answering everyone else.
        if (err == error.Starting and try asked_again.again(ctx)) {
            return;
        }

        std.log.warn("forward {s}: no server: {t}", .{ request.path(), err });
        try response.set_header("Retry-After", "1");
        return response.text(.service_unavailable, "Service Unavailable");
    };
    const port = found orelse return response.text(.not_found, "Not Found");
    const head = try head_of(ctx.arena, request);
    const relayed = ctx.relay(request, .{
        .port = port,
        .head = head,
    }) catch |err| {
        std.log.warn("forward {s} to :{d}: {t}", .{ request.path(), port, err });

        if (err == error.Busy) {
            try response.set_header("Retry-After", "1");
            return response.text(.service_unavailable, "Service Unavailable");
        }

        return response.text(.bad_gateway, "Bad Gateway");
    };

    if (relayed) {
        return;
    }

    // No connection to relay on: the answer is read whole.
    pass(ctx, head, request, response, port) catch |err| {
        std.log.warn("forward {s} to :{d}: {t}", .{ request.path(), port, err });
        response.headers_len = 0;
        response.body = "";
        return response.text(.bad_gateway, "Bad Gateway");
    };
}

/// The request, `head` and its body, sent to the server on `port`, and its whole answer
/// written into `response`, at most the response buffer beside its head.
fn pass(
    ctx: *Context,
    head: []const u8,
    request: *const Request,
    response: *Response,
    port: u16,
) !void {
    std.debug.assert(port > 0);

    const io = Project.of(ctx).io;
    // The answer's head is written beside its body in the same buffer.
    const body_max = ctx.options.response_bytes_max -| head_room_bytes;

    const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    const stream = try address.connect(io, .{
        .mode = .stream,
    });
    defer stream.close(io);

    var out_buffer: [16 << 10]u8 = undefined;
    var writer = stream.writer(io, &out_buffer);

    try writer.interface.writeAll(head);
    try writer.interface.writeAll(request.body);
    try writer.interface.flush();

    var in_buffer: [16 << 10]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    const limit: std.Io.Limit = .limited(@as(usize, body_max) + head_bytes_max);
    const raw = try reader.interface.allocRemaining(ctx.arena, limit);
    const bodiless = request.method() == .head;

    try parse_into(response, raw, bodiless, body_max);
}

/// The request's head as it goes on: `Connection: close`, so the answer ends with the
/// stream.
fn head_of(arena: std.mem.Allocator, request: *const Request) ![]const u8 {
    std.debug.assert(request.path().len > 0);

    var head: std.ArrayList(u8) = .empty;
    const query = request.query();
    const mark: []const u8 = if (query.len > 0) "?" else "";

    try head.print(arena, "{s} {s}{s}{s} HTTP/1.1\r\n", .{
        method_name(request.method()),
        request.path(),
        mark,
        query,
    });

    // `Expect` is left out: the body is here already, and asking the other server to say it
    // may come would only put an informational answer in front of the real one.
    for (request.inner.headers[0..request.inner.headers_len]) |header| {
        const skipped = listed(&hop_by_hop, header.name) or
            std.ascii.eqlIgnoreCase(header.name, "content-length") or
            std.ascii.eqlIgnoreCase(header.name, "x-forwarded-for") or
            std.ascii.eqlIgnoreCase(header.name, "expect");

        if (!skipped) {
            try head.print(arena, "{s}: {s}\r\n", .{ header.name, header.value });
        }
    }

    const visitor = limits.address_of(arena, request.peer(), request.header("x-forwarded-for"));

    if (visitor.len > 0) {
        try head.print(arena, "X-Forwarded-For: {s}\r\n", .{visitor});
    }

    try head.print(arena, "Content-Length: {d}\r\nConnection: close\r\n\r\n", .{
        request.body.len,
    });

    return head.items;
}

fn method_name(method: http.Method) []const u8 {
    std.debug.assert(@tagName(method).len > 0);

    return switch (method) {
        .get => "GET",
        .head => "HEAD",
        .post => "POST",
        .put => "PUT",
        .patch => "PATCH",
        .delete => "DELETE",
        .options => "OPTIONS",
    };
}

/// The other server's whole answer, `raw`, as this server's: its status, headers and body.
fn parse_into(response: *Response, raw: []const u8, bodiless: bool, body_max: u32) !void {
    const head_end = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse return error.CutOff;
    var lines = std.mem.splitSequence(u8, raw[0..head_end], "\r\n");
    const status_line = lines.next() orelse return error.CutOff;
    var parts = std.mem.tokenizeScalar(u8, status_line, ' ');
    const version = parts.next() orelse return error.BadAnswer;

    if (!std.mem.startsWith(u8, version, "HTTP/1.")) {
        return error.BadAnswer;
    }

    const code = std.fmt.parseInt(u16, parts.next() orelse "", 10) catch return error.BadAnswer;
    var length: ?usize = null;

    response.status = status_of(code);

    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.BadAnswer;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");

        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            length = std.fmt.parseInt(usize, value, 10) catch return error.BadAnswer;
        }

        // Chunked answers are never read here: Publr's own server always says its length.
        if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            return error.BadAnswer;
        }

        if (!listed(&hop_by_hop, name) and !listed(&own_headers, name)) {
            try response.add_header(name, value);
        }
    }

    const body = raw[head_end + 4 ..];
    const empty = bodiless or code == 204 or code == 304 or code < 200;
    const wanted = if (empty) 0 else length orelse body.len;

    if (wanted > body_max) {
        return error.TooLarge;
    }

    if (body.len < wanted) {
        return error.CutOff;
    }

    response.body = body[0..wanted];

    std.debug.assert(response.body.len <= body_max);
}

/// The status as this server's enum has it: the same, else the nearest of its class.
fn status_of(code: u16) http.Status {
    std.debug.assert(code <= 999);

    if (std.enums.fromInt(http.Status, code)) |known| {
        return known;
    }

    return switch (code / 100) {
        2 => .ok,
        3 => .found,
        4 => .bad_request,
        else => .bad_gateway,
    };
}

fn listed(names: []const []const u8, name: []const u8) bool {
    std.debug.assert(names.len > 0);

    for (names) |one| {
        if (std.ascii.eqlIgnoreCase(one, name)) {
            return true;
        }
    }

    return false;
}

// Tests: a server on a loopback port answering once with a canned answer, and the
// middleware in an offline app passing requests under `/copies/` to it.

const Canned = struct {
    server: std.Io.net.Server,
    answer_text: []const u8,
    received: [8 << 10]u8 = undefined,
    received_len: usize = 0,

    fn port(canned: *const Canned) u16 {
        return canned.server.socket.address.getPort();
    }

    /// One connection taken: the request read until its body is in, the answer written.
    fn serve_once(canned: *Canned) void {
        std.debug.assert(canned.answer_text.len > 0);

        const io = std.testing.io;
        const stream = canned.server.accept(io) catch return;
        defer stream.close(io);

        var in_buffer: [1024]u8 = undefined;
        var reader = stream.reader(io, &in_buffer);

        while (canned.received_len < canned.received.len) {
            const byte = reader.interface.takeByte() catch break;

            canned.received[canned.received_len] = byte;
            canned.received_len += 1;

            if (complete(canned.received[0..canned.received_len])) {
                break;
            }
        }

        var out_buffer: [1024]u8 = undefined;
        var writer = stream.writer(io, &out_buffer);

        writer.interface.writeAll(canned.answer_text) catch return;
        writer.interface.flush() catch return;
    }

    fn complete(bytes: []const u8) bool {
        std.debug.assert(bytes.len > 0);

        const end = std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse return false;
        const marker = "Content-Length: ";
        const at = std.mem.indexOf(u8, bytes[0..end], marker) orelse return true;
        const rest = bytes[at + marker.len .. end];
        const stop = std.mem.indexOf(u8, rest, "\r\n") orelse rest.len;
        const length = std.fmt.parseInt(usize, rest[0..stop], 10) catch return true;

        return bytes.len >= end + 4 + length;
    }
};

/// The test's servers: `/copies/<port>/...` is the server on that port, `/copies/gone/` none.
fn test_port_of(context: *route.Context, path: []const u8) anyerror!?u16 {
    std.debug.assert(std.mem.startsWith(u8, path, "/copies/"));
    _ = context;

    const rest = path["/copies/".len..];
    const end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;

    return std.fmt.parseInt(u16, rest[0..end], 10) catch null;
}

const TestForwarding = Forwarding(&.{.{
    .owner = "test",
    .forward = .{
        .prefix = "/copies/",
        .port = &test_port_of,
    },
}});

fn untouched(_: *Request, response: *Response, _: *Context) anyerror!void {
    std.debug.assert(response.body.len == 0);

    try response.text(.ok, "core");
}

fn send(app: *http.App, arena: std.mem.Allocator, text: []const u8, body: []const u8) Response {
    std.debug.assert(text.len > 0);

    const parsed = http.parse(text) catch unreachable;
    const wire = parsed.complete;
    var request: Request = .{
        .inner = &wire,
        .body = body,
    };

    return app.handle(arena, &request);
}

test "a request under a forwarded prefix goes on as it came, and its answer comes back" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const listen_at = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var canned: Canned = .{
        .server = try listen_at.listen(io, .{
            .reuse_address = true,
        }),
        .answer_text = "HTTP/1.1 201 Created\r\nContent-Type: text/plain\r\n" ++
            "Set-Cookie: a=1; Path=/copies\r\nSet-Cookie: b=2; Path=/copies\r\n" ++
            "Connection: close\r\nContent-Length: 5\r\n\r\nhello",
    };
    defer canned.server.deinit(io);

    const thread = try std.Thread.spawn(.{}, Canned.serve_once, .{&canned});
    var harness: @import("../sdk.zig").testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    var project: Project = .{
        .connection = &harness.fixture.connection,
        .auth = &harness.auth,
        .io = io,
    };
    var app = http.App.offline(.{});
    app.user_data = &project;
    app.router().use(&TestForwarding.middleware);
    app.router().get("/*", &untouched);
    app.router().post("/*", &untouched);

    const head = try std.fmt.allocPrint(arena, "POST /copies/{d}/admin/save?x=1 HTTP/1.1\r\n" ++
        "Host: admin.localhost:8080\r\nKeep-Alive: timeout=5\r\nX-Kept: yes\r\n" ++
        "Content-Length: 4\r\n\r\n", .{canned.port()});
    const answered = send(&app, arena, head, "body");
    const line = try std.fmt.allocPrint(arena, "POST /copies/{d}/admin/save?x=1 HTTP/1.1", .{
        canned.port(),
    });

    thread.join();

    const sent = canned.received[0..canned.received_len];

    try std.testing.expectEqual(@as(u16, 201), answered.status.code());
    try std.testing.expectEqualStrings("hello", answered.body);
    try std.testing.expect(std.mem.startsWith(u8, sent, line));
    try std.testing.expect(std.mem.indexOf(u8, sent, "Host: admin.localhost:8080\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "X-Kept: yes\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "Keep-Alive") == null);
    try std.testing.expect(std.mem.endsWith(u8, sent, "\r\n\r\nbody"));

    var cookies: u32 = 0;

    for (answered.headers[0..answered.headers_len]) |header| {
        cookies += @intFromBool(std.ascii.eqlIgnoreCase(header.name, "set-cookie"));
        try std.testing.expect(!std.ascii.eqlIgnoreCase(header.name, "connection"));
    }

    try std.testing.expectEqual(@as(u32, 2), cookies);
}

/// A streamed route under the forwarded prefix, as `_actions` is under `/branches/`: never
/// opened, since the forward takes the request whole.
const never_streamed = struct {
    fn open(_: *Request, _: *Response, _: *Context) anyerror!?*anyopaque {
        return error.Opened;
    }

    fn write(_: *anyopaque, _: []const u8) anyerror!void {
        return error.Opened;
    }

    fn finish(_: *anyopaque, _: *Response, _: *Context) anyerror!void {
        return error.Opened;
    }

    fn abort(_: *anyopaque) void {}

    const stream: http.Router.Stream = .{
        .bytes_max = 1 << 20,
        .open = &open,
        .write = &write,
        .finish = &finish,
        .abort = &abort,
    };
};

test "a body for a streamed route under a forwarded prefix goes on whole" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const listen_at = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var canned: Canned = .{
        .server = try listen_at.listen(io, .{
            .reuse_address = true,
        }),
        .answer_text = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok",
    };
    defer canned.server.deinit(io);

    const thread = try std.Thread.spawn(.{}, Canned.serve_once, .{&canned});
    var harness: @import("../sdk.zig").testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    var project: Project = .{
        .connection = &harness.fixture.connection,
        .auth = &harness.auth,
        .io = io,
    };
    var app = http.App.offline(.{});
    app.user_data = &project;
    app.router().use(&TestForwarding.middleware);
    app.router().stream(.post, "/:language/:mount/_actions/:action", &never_streamed.stream);

    const head = try std.fmt.allocPrint(arena, "POST /copies/{d}/_actions/app.w.ask HTTP/1.1\r\n" ++
        "Host: h\r\nContent-Type: application/x-www-form-urlencoded\r\n" ++
        "Content-Length: 9\r\n\r\n", .{canned.port()});
    const answered = send(&app, arena, head, "lat=9&x=1");

    thread.join();

    const sent = canned.received[0..canned.received_len];

    try std.testing.expectEqual(@as(u16, 200), answered.status.code());
    try std.testing.expectEqualStrings("ok", answered.body);
    try std.testing.expect(std.mem.indexOf(u8, sent, "Content-Length: 9\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, sent, "\r\n\r\nlat=9&x=1"));
}

test "a forwarded path no server answers is 404, and a path outside every prefix is core's" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: @import("../sdk.zig").testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    var project: Project = .{
        .connection = &harness.fixture.connection,
        .auth = &harness.auth,
        .io = std.testing.io,
    };
    var app = http.App.offline(.{});
    app.user_data = &project;
    app.router().use(&TestForwarding.middleware);
    app.router().get("/*", &untouched);

    const gone = send(&app, arena, "GET /copies/gone/ HTTP/1.1\r\nHost: h\r\n\r\n", "");

    try std.testing.expectEqual(@as(u16, 404), gone.status.code());

    const core = send(&app, arena, "GET /copiesx/ HTTP/1.1\r\nHost: h\r\n\r\n", "");

    try std.testing.expectEqualStrings("core", core.body);
}

test "an answer's status the server lacks goes back as the nearest of its class" {
    try std.testing.expectEqual(http.Status.found, status_of(307));
    try std.testing.expectEqual(http.Status.bad_request, status_of(410));
    try std.testing.expectEqual(http.Status.not_found, status_of(404));
    try std.testing.expectEqual(http.Status.bad_gateway, status_of(504));
}

test {
    _ = @import("forward_live_tests.zig");
    _ = @import("copy_poll.zig");
    _ = @import("apps_lowering.zig");
    _ = @import("apps_prepare.zig");
    _ = @import("apps_host_tests.zig");
    _ = @import("../lib/copied.zig");
    _ = @import("../adapters/apps/cleared.zig");
}
