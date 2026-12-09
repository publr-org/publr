//! An installed plugin's connection (OAuth 2), on the test plugin `calendar` and a stand-in
//! provider on this machine: started and finished by an administrator, the code swapped in
//! queued work, the token carried by the plugin's own request, refreshed once it ran out,
//! and forgotten on Disconnect.
const std = @import("std");
const registry = @import("../registry.zig");
const plugin_operations = @import("../../operations/plugin.zig");
const plugin_log = @import("../../operations/plugin/log.zig");
const scenarios = @import("scenarios.zig");
const scenarios_remotes = @import("scenarios_remotes.zig");

const Scenario = scenarios.Scenario;
const admin = scenarios.admin;
const module = @embedFile("sandboxed_plugin_calendar");
/// Where `calendar` declares its provider: tokens and events alike.
const provider_port: u16 = 47613;

/// The stand-ins' ports (47613, and 47614 for the relay) are `calendar`'s, fixed when it
/// builds, and taken with `reuse_address`, which on macOS and the BSDs is SO_REUSEPORT too:
/// a second test run on this computer (another checkout's) binds them as well and gets this
/// run's requests. Every run takes this lock first, so they take turns; closing the file
/// lets the next one in, and a run that dies lets go of it with its process.
pub fn ports_held(io: std.Io) !std.Io.File {
    const path = "/tmp/publr-tests-ports-47613-47614.lock";

    std.debug.assert(provider_port == 47613);
    std.debug.assert(std.fs.path.isAbsolute(path));

    return std.Io.Dir.createFileAbsolute(io, path, .{
        .lock = .exclusive,
        .truncate = false,
    });
}

/// What the stand-in provider was sent, and answers.
pub const Exchange = struct {
    reply: []const u8,
    asked: [4096]u8 = undefined,
    asked_len: u32 = 0,

    pub fn sent(exchange: *const Exchange) []const u8 {
        return exchange.asked[0..exchange.asked_len];
    }
};

/// Answers one request on `server` with `exchange.reply`, keeping what was sent (head and
/// body).
pub fn answer(io: std.Io, server: *std.Io.net.Server, exchange: *Exchange) void {
    std.debug.assert(exchange.reply.len > 0);

    const stream = server.accept(io) catch return;
    defer stream.close(io);

    var read_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    var length: u32 = 0;
    var kept: std.ArrayList(u8) = .initBuffer(&exchange.asked);

    for (0..64) |_| {
        const line = reader.interface.takeDelimiterExclusive('\n') catch return;

        reader.interface.toss(1);
        kept.appendSliceBounded(line) catch return;
        kept.appendBounded('\n') catch return;

        if (std.ascii.startsWithIgnoreCase(line, "content-length: ")) {
            const digits = std.mem.trim(u8, line["content-length: ".len..], "\r");

            length = std.fmt.parseInt(u32, digits, 10) catch return;
        }

        if (line.len <= 1) {
            break;
        }
    }

    const body = reader.interface.take(length) catch return;

    kept.appendSliceBounded(body) catch return;
    exchange.asked_len = @intCast(kept.items.len);

    var write_buffer: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);

    writer.interface.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" ++
        "Content-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{
        exchange.reply.len,
        exchange.reply,
    }) catch return;
    writer.interface.flush() catch return;
}

/// Runs the queue once, as `queue-run` would, `ahead_ms` past now.
pub fn drain(scenario: *Scenario, ahead_ms: i64) !void {
    std.debug.assert(ahead_ms >= 0);

    var worker = scenario.ctx(.system);

    worker.outside.production = false;
    worker.now_ms += ahead_ms;
    _ = try registry.SDK.jobs.drain(&worker, 8);
}

fn status_of(scenario: *Scenario) ![]const u8 {
    std.debug.assert(module.len > 0);

    const listed = try scenario.call(admin, "connection.list", "{\"plugin\":\"calendar\"}");
    const marker = "\"status\":\"";
    const at = std.mem.indexOf(u8, listed, marker) orelse return error.TestUnexpectedResult;
    const rest = listed[at + marker.len ..];

    return rest[0 .. std.mem.indexOfScalar(u8, rest, '"') orelse 0];
}

/// The plugin's job sends to the stand-in; answers what it was sent.
fn asked_out(scenario: *Scenario, server: *std.Io.net.Server, ahead_ms: i64) ![]const u8 {
    std.debug.assert(ahead_ms >= 0);

    const io = std.testing.io;
    const events = "{\"url\":\"http://localhost:47613/events\"}";
    var exchange: Exchange = .{
        .reply = "{\"items\":[]}",
    };

    _ = try scenario.call(admin, "calendar.ask", events);

    const answering = try std.Thread.spawn(.{}, answer, .{ io, server, &exchange });

    try drain(scenario, ahead_ms);
    answering.join();

    return scenario.harness.fixed.allocator().dupe(u8, exchange.sent());
}

test "a connection: approved, swapped in queued work, carried, refreshed, disconnected" {
    const Environment = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    const secret_key = "22222222222222222222222222222222" ++ "22222222222222222222222222222222";

    const key_set = Environment.setenv("PUBLR_SECRET_KEY", secret_key, 1);

    try std.testing.expectEqual(@as(c_int, 0), key_set);
    defer _ = Environment.unsetenv("PUBLR_SECRET_KEY");

    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    _ = try scenarios_remotes.put(&scenario, "calendar.wasm", module);

    var enabling = scenario.ctx(.system);

    _ = try registry.SDK.dispatch(&enabling, plugin_operations.Enable, .{
        .names = &.{"calendar"},
        .grants = &.{.{
            .key = "http.fetch",
            .on = true,
            .domains = &.{"localhost"},
        }},
    });

    // The token is never a field to paste: only the client's id and secret are.
    var reading = scenario.ctx(.system);
    const detail = try registry.SDK.dispatch(&reading, plugin_operations.Get, .{
        .name = "calendar",
    });

    try std.testing.expectEqual(@as(usize, 2), detail.secrets.len);
    try std.testing.expectEqualStrings("none", try status_of(&scenario));

    // Without the client id, Connect cannot start.
    const start_in = "{\"plugin\":\"calendar\",\"name\":\"calendar\"," ++
        "\"return_url\":\"http://h/auth/calendar/calendar/back\"," ++
        "\"state\":\"s1\",\"code_challenge\":\"c1\"}";

    try std.testing.expectError(error.Failed, scenario.call(admin, "connection.start", start_in));

    _ = try scenario.call(
        admin,
        "secret.set",
        "{\"name\":\"CALENDAR_CLIENT_ID\",\"value\":\"id-1\"}",
    );
    _ = try scenario.call(
        admin,
        "secret.set",
        "{\"name\":\"CALENDAR_CLIENT_SECRET\",\"value\":\"shh-1\"}",
    );

    const started = try scenario.call(admin, "connection.start", start_in);

    try std.testing.expect(std.mem.indexOf(u8, started, "client_id=id-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, started, "state=s1") != null);
    try std.testing.expect(std.mem.indexOf(u8, started, "shh-1") == null);

    // The return keeps the code; the swap waits for the queue.
    const finished = try scenario.call(admin, "connection.finish", "{\"plugin\":\"calendar\"," ++
        "\"name\":\"calendar\",\"code\":\"code-1\"," ++
        "\"verifier\":\"vvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvv\"," ++
        "\"return_url\":\"http://h/auth/calendar/calendar/back\"}");

    try std.testing.expect(std.mem.indexOf(u8, finished, "code-1") == null);
    try std.testing.expectEqualStrings("connecting", try status_of(&scenario));

    const io = std.testing.io;
    const held = try ports_held(io);
    defer held.close(io);

    const address = try std.Io.net.IpAddress.parse("127.0.0.1", provider_port);
    // Another test run waits on `ports_held`: the port taken here is another program's, and
    // the test is skipped rather than failed.
    var server = address.listen(io, .{
        .reuse_address = true,
    }) catch |err| switch (err) {
        error.AddressInUse => return error.SkipZigTest,
        else => return err,
    };
    defer server.deinit(io);

    var swap: Exchange = .{
        .reply = "{\"access_token\":\"tok-1\",\"refresh_token\":\"ref-1\",\"expires_in\":3600}",
    };
    const swapping = try std.Thread.spawn(.{}, answer, .{ io, &server, &swap });

    try drain(&scenario, 0);
    swapping.join();

    const swapped = swap.sent();

    try std.testing.expect(std.mem.startsWith(u8, swapped, "POST /token "));
    try std.testing.expect(std.mem.indexOf(u8, swapped, "grant_type=authorization_code") != null);
    try std.testing.expect(std.mem.indexOf(u8, swapped, "code=code-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, swapped, "client_secret=shh-1") != null);
    try std.testing.expectEqualStrings("connected", try status_of(&scenario));

    // The plugin's own request carries the token, filled as it leaves.
    const carried = try asked_out(&scenario, &server, 0);

    try std.testing.expect(std.mem.indexOf(u8, carried, "Bearer tok-1") != null);

    // Run out: refreshed first with the refresh token, then the request carries the new one.
    var renew: Exchange = .{
        .reply = "{\"access_token\":\"tok-2\",\"expires_in\":3600}",
    };
    const renewing = try std.Thread.spawn(.{}, answer, .{ io, &server, &renew });
    var events: Exchange = .{
        .reply = "{\"items\":[]}",
    };

    _ = try scenario.call(admin, "calendar.ask", "{\"url\":\"http://localhost:47613/events\"}");

    const sending = try std.Thread.spawn(.{}, answer_after, .{ io, &server, &events, renewing });

    try drain(&scenario, 2 * 60 * 60 * 1000);
    sending.join();

    try std.testing.expect(std.mem.indexOf(u8, renew.sent(), "refresh_token=ref-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, events.sent(), "Bearer tok-2") != null);

    // Disconnected: forgotten, and the plugin's request is refused as missing.
    _ = try scenario.call(admin, "connection.remove", "{\"plugin\":\"calendar\"," ++
        "\"name\":\"calendar\"}");
    try std.testing.expectEqualStrings("none", try status_of(&scenario));

    _ = try scenario.call(admin, "calendar.ask", "{\"url\":\"http://localhost:47613/events\"}");
    try drain(&scenario, 0);

    var log_reading = scenario.ctx(.system);
    const log = try registry.SDK.dispatch(&log_reading, plugin_log.Log, .{
        .name = "calendar",
    });

    try std.testing.expect(std.mem.indexOf(u8, log.lines[0].line, "Not sent") != null);
}

/// The second of two requests in a row: answered once the first one's thread is done.
pub fn answer_after(
    io: std.Io,
    server: *std.Io.net.Server,
    exchange: *Exchange,
    first: std.Thread,
) void {
    std.debug.assert(exchange.reply.len > 0);

    first.join();
    answer(io, server, exchange);
}
