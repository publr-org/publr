//! An installed plugin's connection through its author's relay: the test plugin
//! `calendar`'s `relayed`, a real relay (`publr relay`'s answers) on port 47614 and a
//! stand-in provider on 47613. The site sends only the challenge; the relay's page binds the
//! browser; the provider's return opens only in that browser; the swap and refresh carry the
//! relay's client secret, which the site never holds; the token goes with the plugin's own
//! request.
const std = @import("std");
const registry = @import("../registry.zig");
const plugin_operations = @import("../../operations/plugin.zig");
const scenarios = @import("scenarios.zig");
const scenarios_remotes = @import("scenarios_remotes.zig");
const connected = @import("scenarios_connections.zig");
const answer = @import("../relay/answer.zig");

const Scenario = scenarios.Scenario;
const admin = scenarios.admin;
const module = @embedFile("sandboxed_plugin_calendar");
const relay_port: u16 = 47614;
const provider_port: u16 = 47613;
const challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM";
const verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk0000";
const site_return = "http://admin.localhost/auth/calendar/relayed/back";

/// The relay's answer to one request, as a browser or a site reads it.
const Answer = struct {
    status: u16,
    location: []const u8 = "",
    cookie: []const u8 = "",
    body: []const u8 = "",
};

/// The relay serving `count` connections, one after another.
fn serving(service: *const answer.Service, server: *std.Io.net.Server, count: u32) void {
    std.debug.assert(count > 0);

    for (0..count) |_| {
        const stream = server.accept(service.io) catch return;

        answer.serve_one(service, stream);
    }
}

/// One request to the relay, as a browser sends it, and its whole answer.
fn visit(
    arena: std.mem.Allocator,
    method: []const u8,
    target: []const u8,
    cookie: []const u8,
    form: []const u8,
) !Answer {
    std.debug.assert(target.len > 0 and target[0] == '/');

    const io = std.testing.io;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", relay_port);
    const stream = try address.connect(io, .{
        .mode = .stream,
    });
    defer stream.close(io);

    var write_buffer: [8192]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);

    try writer.interface.print("{s} {s} HTTP/1.1\r\nHost: localhost:{d}\r\n" ++
        "Connection: close\r\n", .{
        method,
        target,
        relay_port,
    });

    if (cookie.len > 0) {
        try writer.interface.print("Cookie: {s}\r\n", .{cookie});
    }

    if (form.len > 0) {
        try writer.interface.print("Content-Type: application/x-www-form-urlencoded\r\n" ++
            "Content-Length: {d}\r\n", .{form.len});
    }

    try writer.interface.print("\r\n{s}", .{form});
    try writer.interface.flush();

    var read_buffer: [16 << 10]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const whole = try reader.interface.allocRemaining(arena, .limited(64 << 10));

    return read_answer(whole);
}

fn read_answer(whole: []const u8) Answer {
    std.debug.assert(whole.len > 12);

    const head_end = std.mem.indexOf(u8, whole, "\r\n\r\n") orelse whole.len;
    var lines = std.mem.splitSequence(u8, whole[0..head_end], "\r\n");
    const status_line = lines.next().?;
    var read: Answer = .{
        .status = std.fmt.parseInt(u16, status_line[9..12], 10) catch 0,
        .body = if (head_end + 4 <= whole.len) whole[head_end + 4 ..] else "",
    };

    while (lines.next()) |line| {
        if (std.ascii.startsWithIgnoreCase(line, "location: ")) {
            read.location = line["location: ".len..];
        }

        if (std.ascii.startsWithIgnoreCase(line, "set-cookie: ")) {
            const value = line["set-cookie: ".len..];

            read.cookie = value[0 .. std.mem.indexOfScalar(u8, value, ';') orelse value.len];
        }
    }

    return read;
}

/// The value of `name` in a URL's query, as sent.
fn query_of(url: []const u8, name: []const u8) []const u8 {
    std.debug.assert(name.len > 0);

    const query = url[(std.mem.indexOfScalar(u8, url, '?') orelse return "") + 1 ..];
    var parts = std.mem.splitScalar(u8, query, '&');

    while (parts.next()) |part| {
        if (std.mem.startsWith(u8, part, name) and part.len > name.len and part[name.len] == '=') {
            return part[name.len + 1 ..];
        }
    }

    return "";
}

fn status_of(scenario: *Scenario) ![]const u8 {
    const listed = try scenario.call(admin, "connection.list", "{\"plugin\":\"calendar\"}");
    const at = std.mem.indexOf(u8, listed, "\"name\":\"relayed\"") orelse
        return error.TestUnexpectedResult;
    const marker = "\"status\":\"";
    const from = at + (std.mem.indexOf(u8, listed[at..], marker) orelse 0) + marker.len;
    const rest = listed[from..];

    std.debug.assert(module.len > 0);

    return rest[0 .. std.mem.indexOfScalar(u8, rest, '"') orelse 0];
}

test "a connection through a relay: the browser bound, the secret kept there, refreshed" {
    const Environment = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    const secret_key = "33333333333333333333333333333333" ++ "33333333333333333333333333333333";

    const key_set = Environment.setenv("PUBLR_SECRET_KEY", secret_key, 1);

    try std.testing.expectEqual(@as(c_int, 0), key_set);
    defer _ = Environment.unsetenv("PUBLR_SECRET_KEY");

    const io = std.testing.io;
    const held = try connected.ports_held(io);
    defer held.close(io);

    const relay_address = try std.Io.net.IpAddress.parse("127.0.0.1", relay_port);
    var relay_server = relay_address.listen(io, .{
        .reuse_address = true,
    }) catch |err| switch (err) {
        error.AddressInUse => return error.SkipZigTest,
        else => return err,
    };
    defer relay_server.deinit(io);

    const provider_address = try std.Io.net.IpAddress.parse("127.0.0.1", provider_port);
    var provider = provider_address.listen(io, .{
        .reuse_address = true,
    }) catch |err| switch (err) {
        error.AddressInUse => return error.SkipZigTest,
        else => return err,
    };
    defer provider.deinit(io);

    const service: answer.Service = .{
        .io = io,
        .file = .{
            .origin = "http://localhost:47614",
            .providers = &.{.{
                .name = "standin",
                .label = "Stand-in Calendar",
                .authorize_url = "http://localhost:47613/authorize",
                .token_url = "http://localhost:47613/token",
                .client_id = "relay-app",
                .client_secret_variable = "UNUSED",
                .scopes = &.{"calendar.read"},
            }},
        },
        .key = @splat(9),
        .client_secrets = &.{"relay-shh"},
    };

    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    const arena = scenario.harness.fixed.allocator();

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

    // Nothing set: the relay connects. The site's address to it carries the challenge only.
    const started = try scenario.call(admin, "connection.start", "{\"plugin\":\"calendar\"," ++
        "\"name\":\"relayed\",\"return_url\":\"" ++ site_return ++ "\",\"state\":\"s2\"," ++
        "\"code_challenge\":\"" ++ challenge ++ "\"}");

    try std.testing.expect(std.mem.indexOf(u8, started, "http://localhost:47614/standin/start?") !=
        null);
    try std.testing.expect(std.mem.indexOf(u8, started, verifier) == null);

    const start_target = started[std.mem.indexOf(u8, started, "/standin/start?").?..];
    const target = start_target[0..std.mem.indexOfScalar(u8, start_target, '"').?];
    const relaying = try std.Thread.spawn(.{}, serving, .{ &service, &relay_server, 7 });

    // The relay's page names the site and binds this browser.
    const page = try visit(arena, "GET", target, "", "");

    try std.testing.expectEqual(@as(u16, 200), page.status);
    try std.testing.expect(std.mem.indexOf(u8, page.body, "<strong>admin.localhost</strong>") !=
        null);
    try std.testing.expect(std.mem.startsWith(u8, page.cookie, "publr_relay="));

    const nonce = page.cookie["publr_relay=".len..];
    const form = try std.fmt.allocPrint(arena, "{s}&nonce={s}", .{
        target[std.mem.indexOfScalar(u8, target, '?').? + 1 ..],
        nonce,
    });

    // Continue from another site's page carries no cookie: refused.
    const forged = try visit(arena, "POST", "/standin/start", "", form);

    try std.testing.expectEqual(@as(u16, 400), forged.status);

    // Continue: on to the provider with the relay's client and return, the site's challenge.
    const going = try visit(arena, "POST", "/standin/start", page.cookie, form);

    try std.testing.expectEqual(@as(u16, 303), going.status);
    try std.testing.expect(std.mem.startsWith(
        u8,
        going.location,
        "http://localhost:47613/authorize?",
    ));
    try std.testing.expectEqualStrings("relay-app", query_of(going.location, "client_id"));
    try std.testing.expectEqualStrings(challenge, query_of(going.location, "code_challenge"));
    try std.testing.expectEqualStrings(
        "http%3A%2F%2Flocalhost%3A47614%2Fstandin%2Fback",
        query_of(going.location, "redirect_uri"),
    );

    // The provider's return: refused in a browser that did not start it, else on to the site.
    const sealed_state = query_of(going.location, "state");
    const back = try std.fmt.allocPrint(arena, "/standin/back?code=code-r&state={s}", .{
        sealed_state,
    });
    const other_browser = "publr_relay=00000000000000000000000000000000";
    const elsewhere = try visit(arena, "GET", back, other_browser, "");

    try std.testing.expectEqual(@as(u16, 400), elsewhere.status);

    const returned = try visit(arena, "GET", back, page.cookie, "");

    try std.testing.expectEqual(@as(u16, 303), returned.status);
    try std.testing.expectEqualStrings(site_return ++ "?code=code-r&state=s2", returned.location);

    _ = try scenario.call(admin, "connection.finish", "{\"plugin\":\"calendar\"," ++
        "\"name\":\"relayed\",\"code\":\"code-r\",\"verifier\":\"" ++ verifier ++ "\"," ++
        "\"return_url\":\"" ++ site_return ++ "\"}");
    try std.testing.expectEqualStrings("connecting", try status_of(&scenario));

    // The swap: the site sends code and verifier to the relay, which adds its secret.
    var swap: connected.Exchange = .{
        .reply = "{\"access_token\":\"tok-r\",\"refresh_token\":\"ref-r\",\"expires_in\":3600}",
    };
    const swapping = try std.Thread.spawn(.{}, connected.answer, .{ io, &provider, &swap });

    try connected.drain(&scenario, 0);
    swapping.join();

    const swapped = swap.sent();

    try std.testing.expect(std.mem.indexOf(u8, swapped, "code=code-r") != null);
    try std.testing.expect(std.mem.indexOf(u8, swapped, "code_verifier=" ++ verifier) != null);
    try std.testing.expect(std.mem.indexOf(u8, swapped, "client_secret=relay-shh") != null);
    try std.testing.expect(std.mem.indexOf(u8, swapped, "client_id=relay-app") != null);
    try std.testing.expectEqualStrings("connected", try status_of(&scenario));

    // The plugin's own request carries the token.
    var events: connected.Exchange = .{
        .reply = "{\"items\":[]}",
    };

    _ = try scenario.call(admin, "calendar.ask", "{\"url\":\"http://localhost:47613/events\"," ++
        "\"relayed\":true}");

    const sending = try std.Thread.spawn(.{}, connected.answer, .{ io, &provider, &events });

    try connected.drain(&scenario, 0);
    sending.join();
    try std.testing.expect(std.mem.indexOf(u8, events.sent(), "Bearer tok-r") != null);

    // Run out: refreshed through the relay, then the request carries the new token.
    var renew: connected.Exchange = .{
        .reply = "{\"access_token\":\"tok-r2\",\"expires_in\":3600}",
    };
    var later: connected.Exchange = .{
        .reply = "{\"items\":[]}",
    };
    const renewing = try std.Thread.spawn(.{}, connected.answer, .{ io, &provider, &renew });

    _ = try scenario.call(admin, "calendar.ask", "{\"url\":\"http://localhost:47613/events\"," ++
        "\"relayed\":true}");

    const again = try std.Thread.spawn(.{}, connected.answer_after, .{
        io,
        &provider,
        &later,
        renewing,
    });

    try connected.drain(&scenario, 2 * 60 * 60 * 1000);
    again.join();
    relaying.join();

    try std.testing.expect(std.mem.indexOf(u8, renew.sent(), "refresh_token=ref-r") != null);
    try std.testing.expect(std.mem.indexOf(u8, renew.sent(), "client_secret=relay-shh") != null);
    try std.testing.expect(std.mem.indexOf(u8, later.sent(), "Bearer tok-r2") != null);

    const listed = try scenario.call(admin, "connection.list", "{\"plugin\":\"calendar\"}");

    try std.testing.expect(std.mem.indexOf(u8, listed, "\"relay_host\":\"localhost:47614\"") !=
        null);
    try std.testing.expect(std.mem.indexOf(u8, listed, "tok-r") == null);
}
