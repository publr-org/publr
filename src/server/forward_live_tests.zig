//! The forward on a server that runs (`forward.zig`): a copy still starting is asked for
//! again while everyone else is answered, then its answer is relayed; and a command run as a
//! process of its own (`copy_run.zig`) answers from the loop, never waited for.
const std = @import("std");
const http = @import("../lib/http.zig");
const route = @import("../sdk/plugin/route.zig");
const forward = @import("forward.zig");
const copy_run = @import("copy_run.zig");
const Project = @import("project.zig").Project;
const Harness = @import("../sdk.zig").testing.Harness;

/// A server on a loopback port answering one request with `hello`.
const Origin = struct {
    server: std.Io.net.Server,
    failed: bool = false,

    fn serve_once(origin: *Origin) void {
        std.debug.assert(!origin.failed);

        // Dropped error: a failed exchange is the test's `failed`, and its client gets no
        // answer.
        origin.exchange() catch {
            origin.failed = true;
        };
    }

    fn exchange(origin: *Origin) !void {
        std.debug.assert(!origin.failed);

        const io = std.testing.io;
        const stream = try origin.server.accept(io);
        defer stream.close(io);

        var in_buffer: [1024]u8 = undefined;
        var reader = stream.reader(io, &in_buffer);
        var tail: u32 = 0;

        // The head, to its blank line: the test's requests carry no body.
        while (tail < 4) {
            const byte = try reader.interface.takeByte();

            tail = if (byte == "\r\n\r\n"[tail]) tail + 1 else @intFromBool(byte == '\r');
        }

        var out_buffer: [256]u8 = undefined;
        var writer = stream.writer(io, &out_buffer);

        try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n" ++
            "Connection: close\r\n\r\nhello");
        try writer.interface.flush();
    }
};

/// `/copies/<port>/<until_ms>/…`: still starting until `until_ms`, then the server on `port`.
fn starting_port_of(context: *route.Context, path: []const u8) anyerror!?u16 {
    std.debug.assert(std.mem.startsWith(u8, path, "/copies/"));
    _ = context;

    var parts = std.mem.splitScalar(u8, path["/copies/".len..], '/');
    const port = try std.fmt.parseInt(u16, parts.next() orelse "", 10);
    const until_ms = try std.fmt.parseInt(i64, parts.next() orelse "", 10);

    if (std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds() < until_ms) {
        return error.Starting;
    }

    return port;
}

const StartingForwarding = forward.Forwarding(&.{.{
    .owner = "test",
    .forward = .{
        .prefix = "/copies/",
        .port = &starting_port_of,
    },
}});

/// One request sent, the whole answer read, and when it ended.
const Client = struct {
    port: u16,
    request: []const u8,
    received: [64 << 10]u8 = undefined,
    received_len: usize = 0,
    done_ms: i64 = 0,
    done: std.atomic.Value(bool) = .init(false),

    fn run(client: *Client) void {
        std.debug.assert(client.request.len > 0);

        // Dropped error: a failed exchange leaves its answer empty, which the test checks.
        client.exchange() catch {
            client.received_len = 0;
        };
        client.done_ms = now_ms();
        client.done.store(true, .release);
    }

    fn exchange(client: *Client) !void {
        std.debug.assert(client.port > 0);

        const io = std.testing.io;
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", client.port);
        const stream = try address.connect(io, .{
            .mode = .stream,
        });
        defer stream.close(io);

        var out_buffer: [512]u8 = undefined;
        var writer = stream.writer(io, &out_buffer);

        try writer.interface.writeAll(client.request);
        try writer.interface.flush();

        var in_buffer: [4096]u8 = undefined;
        var reader = stream.reader(io, &in_buffer);

        client.received_len = try reader.interface.readSliceShort(&client.received);
    }

    fn body(client: *const Client) []const u8 {
        const received = client.received[0..client.received_len];
        const at = std.mem.indexOf(u8, received, "\r\n\r\n") orelse return "";

        return received[at + 4 ..];
    }
};

fn now_ms() i64 {
    return std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds();
}

fn other(request: *http.Request, response: *http.Response, ctx: *http.Context) anyerror!void {
    std.debug.assert(request.path().len > 0);
    _ = ctx;

    try response.text(.ok, "other");
}

fn serve_until(app: *http.App, clients: []const *Client) !void {
    std.debug.assert(clients.len > 0);

    var ticks: u32 = 0;

    while (ticks < 4000) : (ticks += 1) {
        var all = true;

        for (clients) |client| all = all and client.done.load(.acquire);

        if (all) {
            return;
        }

        try app.engine.tick(5);
    }

    return error.Timeout;
}

fn live_app(project: *Project) !http.App {
    std.debug.assert(project.folder.len == 0 or project.db_path.len > 0);

    var app = try http.App.init(std.testing.allocator, .{
        .port = 0,
        .connections_max = 8,
        .request_bytes_max = 16 << 10,
        .response_bytes_max = 64 << 10,
    });

    app.user_data = project;
    app.router().use(&StartingForwarding.middleware);
    app.router().get("/other", &other);
    app.router().get("/command", &command);

    return app;
}

test "a copy still starting is asked for again while others are answered, then relayed" {
    const io = std.testing.io;
    const listen_at = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var origin: Origin = .{
        .server = try listen_at.listen(io, .{
            .reuse_address = true,
        }),
    };
    defer origin.server.deinit(io);

    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    var project: Project = .{
        .connection = &harness.fixture.connection,
        .auth = &harness.auth,
        .io = io,
    };
    var app = try live_app(&project);
    defer app.deinit();

    const port = try app.engine.bound_port();
    const started_ms = now_ms();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const request = try std.fmt.allocPrint(arena_state.allocator(), "GET /copies/{d}/{d}/x " ++
        "HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n", .{
        origin.server.socket.address.getPort(),
        started_ms + 600,
    });
    var copy: Client = .{
        .port = port,
        .request = request,
    };
    var others: Client = .{
        .port = port,
        .request = "GET /other HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n",
    };
    const origin_thread = try std.Thread.spawn(.{}, Origin.serve_once, .{&origin});
    const copy_thread = try std.Thread.spawn(.{}, Client.run, .{&copy});

    var ticks: u32 = 0;

    while (ticks < 20) : (ticks += 1) {
        try app.engine.tick(5);
    }

    const other_thread = try std.Thread.spawn(.{}, Client.run, .{&others});
    try serve_until(&app, &.{ &copy, &others });
    copy_thread.join();
    other_thread.join();
    origin_thread.join();

    try std.testing.expectEqualStrings("hello", copy.body());
    try std.testing.expectEqualStrings("other", others.body());
    try std.testing.expect(copy.done_ms - started_ms >= 600);
    try std.testing.expect(others.done_ms < copy.done_ms);
}

/// A shell writing 3 MB of `abc…`, then a line to its errors, exiting 2.
const script = "yes abcdefghijklmno | head -c 3000000; echo oops >&2; exit 2";

/// As `/api/cli` answers a command in a copy: the output streamed into the answer's file,
/// then the exit code and errors.
fn command(request: *http.Request, response: *http.Response, ctx: *http.Context) anyerror!void {
    std.debug.assert(request.path().len > 0);

    if (ctx.worked()) |work| {
        const ran = copy_run.of(work).?;
        const err = try std.json.Stringify.valueAlloc(ctx.arena, try ran.errors(), .{});
        const tail = try std.fmt.allocPrint(ctx.arena, ",\"code\":{d},\"err\":{s}}}", .{
            ran.code,
            err,
        });

        try std.testing.expect(ran.filed);
        try std.testing.expect(try ran.send(response, tail));
        return;
    }

    const project = Project.of(ctx);
    const argv = [_][]const u8{ "/bin/sh", "-c", script };

    switch (try copy_run.start(ctx, project, &argv, "{\"out\":\"")) {
        .started => {},
        else => |other_start| return response.text(.internal_server_error, @tagName(other_start)),
    }
}

test "a command's output streams into its answer while others are answered" {
    if (!copy_run.supported) {
        return error.SkipZigTest;
    }

    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try temporary.dir.realPathFileAlloc(io, ".", arena);
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    var project: Project = .{
        .connection = &harness.fixture.connection,
        .auth = &harness.auth,
        .io = io,
        .folder = root,
        .db_path = try std.fs.path.join(arena, &.{ root, "publr.db" }),
    };
    var app = try live_app(&project);
    defer app.deinit();

    const port = try app.engine.bound_port();
    const received = try arena.create(Client);
    received.* = .{
        .port = port,
        .request = "GET /command HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n",
    };
    const big = try arena.alloc(u8, 4 << 20);
    var reader = BigClient{
        .client = received,
        .big = big,
    };
    var others: Client = .{
        .port = port,
        .request = "GET /other HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n",
    };
    const thread = try std.Thread.spawn(.{}, BigClient.run, .{&reader});

    var ticks: u32 = 0;

    while (ticks < 400 and app.engine.works.len == 0) : (ticks += 1) {
        try app.engine.tick(5);
    }

    const other_thread = try std.Thread.spawn(.{}, Client.run, .{&others});
    try serve_until(&app, &.{&others});
    other_thread.join();
    try std.testing.expectEqualStrings("other", others.body());

    try serve_until(&app, &.{received});
    thread.join();

    const at = std.mem.indexOf(u8, big[0..reader.len], "\r\n\r\n").?;
    const Answer = struct {
        out: []const u8,
        code: u8,
        err: []const u8,
    };
    const answer = try std.json.parseFromSliceLeaky(Answer, arena, big[at + 4 .. reader.len], .{});

    try std.testing.expectEqual(@as(usize, 3_000_000), answer.out.len);
    try std.testing.expectEqualStrings("abcdefghijklmno\n", answer.out[0..16]);
    try std.testing.expectEqual(@as(u8, 2), answer.code);
    try std.testing.expectEqualStrings("oops\n", answer.err);
    try std.testing.expectEqual(@as(u32, 0), app.engine.works.len);
}

/// A client reading an answer of megabytes into `big`.
const BigClient = struct {
    client: *Client,
    big: []u8,
    len: usize = 0,

    fn run(reader: *BigClient) void {
        std.debug.assert(reader.big.len > 0);

        // Dropped error: a failed exchange leaves its answer empty, which the test checks.
        reader.exchange() catch {
            reader.len = 0;
        };
        reader.client.done.store(true, .release);
    }

    fn exchange(reader: *BigClient) !void {
        std.debug.assert(reader.big.len > 0);

        const io = std.testing.io;
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", reader.client.port);
        const stream = try address.connect(io, .{
            .mode = .stream,
        });
        defer stream.close(io);

        var out_buffer: [512]u8 = undefined;
        var writer = stream.writer(io, &out_buffer);

        try writer.interface.writeAll(reader.client.request);
        try writer.interface.flush();

        var in_buffer: [64 << 10]u8 = undefined;
        var stream_reader = stream.reader(io, &in_buffer);

        reader.len = try stream_reader.interface.readSliceShort(reader.big);
    }
};

test "a message to another server goes out without waiting for it to read or answer" {
    const io = std.testing.io;
    const operator = @import("operator.zig");
    const listen_at = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try listen_at.listen(io, .{
        .reuse_address = true,
    });
    defer server.deinit(io);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const session: operator.Session = .{
        .port = server.socket.address.getPort(),
        .key = @splat('k'),
    };

    // Nobody has taken the connection yet, and nobody ever answers: sent all the same.
    const started_ms = now_ms();
    try operator.send(io, arena_state.allocator(), session, "/_publr/branch/stop", "{}");
    try std.testing.expect(now_ms() - started_ms < 1000);

    const stream = try server.accept(io);
    defer stream.close(io);

    var buffer: [1024]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    var received: [1024]u8 = undefined;
    const got = try reader.interface.readSliceShort(&received);
    const text = received[0..got];

    try std.testing.expect(std.mem.startsWith(u8, text, "POST /_publr/branch/stop HTTP/1.1\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, text, "X-Publr-Operator: kkkk") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, "\r\n\r\n{}"));
}
