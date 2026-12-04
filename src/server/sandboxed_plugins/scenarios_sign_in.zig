//! Sign-in providers from an installed plugin, on the test plugin `doorman`: offered on the
//! login page, a link asked for and used once, and an exchange that reaches its provider
//! only while it runs.
const std = @import("std");
const registry = @import("../registry.zig");
const plugin_operations = @import("../../operations/plugin.zig");
const identity_operations = @import("../../operations/identity.zig");
const providers = @import("../../operations/identity/providers.zig");
const steps = @import("../../operations/identity/sign_in_steps.zig");
const scenarios = @import("scenarios.zig");
const scenarios_remotes = @import("scenarios_remotes.zig");

const Scenario = scenarios.Scenario;
const admin = scenarios.admin;

fn installed(scenario: *Scenario) !void {
    const added = try scenarios_remotes.put(
        scenario,
        "doorman.wasm",
        @embedFile("sandboxed_plugin_doorman"),
    );
    var enabling = scenario.ctx(.system);

    std.debug.assert(added.name.len > 0);

    _ = try registry.SDK.dispatch(&enabling, plugin_operations.Enable, .{
        .names = &.{added.name},
        .grants = &.{.{
            .key = "http.fetch",
            .on = true,
        }},
    });
}

test "an installed plugin's providers are offered and its link signs in once" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    var before = scenario.ctx(.system);
    const none = try providers.offered(&before);
    try std.testing.expectEqual(@as(usize, 0), none.len);

    try installed(&scenario);

    var system = scenario.ctx(.system);
    const offered = try providers.offered(&system);
    try std.testing.expectEqual(@as(usize, 2), offered.len);
    try std.testing.expectEqualStrings("doorman_link", offered[0].name);
    try std.testing.expectEqualStrings("ask", offered[0].way);
    try std.testing.expectEqualStrings("Email me a link", offered[0].label);
    try std.testing.expectEqualStrings("doorman", offered[1].name);
    try std.testing.expectEqualStrings("redirect", offered[1].way);

    var asking = scenario.ctx(.system);
    const sent = try registry.SDK.dispatch(&asking, identity_operations.links.Ask, .{
        .provider = "doorman_link",
        .value = "Admin@Example.com",
        .origin = "https://example.com",
        .next = "/admin",
    });
    try std.testing.expectEqualStrings("admin@example.com", sent.value);

    const kept = try scenario.call(admin, "doorman.last", "{}");
    const marker = "/auth/doorman_link/callback?code=";
    const at = std.mem.indexOf(u8, kept, marker) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, kept, "https://example.com" ++ marker) != null);
    const code = kept[at + marker.len ..][0..identity_operations.links.code_len];

    var using = scenario.ctx(.system);
    const used = try registry.SDK.dispatch(&using, identity_operations.links.UseLink, .{
        .provider = "doorman_link",
        .code = code,
    });
    try std.testing.expectEqualStrings("admin@example.com", used.value);
    try std.testing.expect(used.asked);

    var again = scenario.ctx(.system);
    try std.testing.expectError(
        error.BadCredentials,
        registry.SDK.dispatch(&again, identity_operations.links.UseLink, .{
            .provider = "doorman_link",
            .code = code,
        }),
    );

    var exchanging = scenario.ctx(.system);
    const provider = (try providers.find(&exchanging, "doorman_link")).?;
    const claims = try steps.exchange(&exchanging, provider, .{
        .code = code,
        .value = used.value,
    }, 10_000);
    try std.testing.expectEqualStrings("doorman_link", claims.provider);
    try std.testing.expectEqualStrings("admin@example.com", claims.subject);
    try std.testing.expect(claims.verified);
}

test "an installed provider's exchange reaches its provider, and only while it runs" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    try installed(&scenario);

    const io = std.testing.io;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);

    const arena = scenario.harness.fixed.allocator();
    const port = try std.fmt.allocPrint(arena, "{d}", .{server.socket.address.getPort()});

    var system = scenario.ctx(.system);
    // A local server stands in for the provider: refused under production's rules.
    system.outside.production = false;
    const provider = (try providers.find(&system, "doorman")).?;
    const answering = try std.Thread.spawn(.{}, scenarios.answer_once, .{ io, &server });
    const claims = try steps.exchange(&system, provider, .{
        .code = port,
    }, 10_000);

    // Nothing came: let the waiting server go before saying so.
    if (!std.mem.eql(u8, claims.subject, "fetch:answered")) {
        const stream = try server.socket.address.connect(io, .{
            .mode = .stream,
        });
        stream.close(io);
    }

    answering.join();
    try std.testing.expectEqualStrings("fetch:answered", claims.subject);

    // Called as an operation, outside an exchange: no request waits on another server.
    const input = try std.fmt.allocPrint(arena, "{{\"code\":\"{s}\"}}", .{port});
    const outside = try scenario.call(admin, "doorman.exchange", input);
    try std.testing.expect(std.mem.indexOf(u8, outside, "fetch:answered") == null);
}
