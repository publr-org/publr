//! A plugin's data browsed in the admin, on the test plugin `sampler`: Its data offers Browse
//! for each piece with entries, and a piece's page lists them 50 a page, read only.
const std = @import("std");
const scenarios = @import("scenarios.zig");
const scenarios_remotes = @import("scenarios_remotes.zig");

const Scenario = scenarios.Scenario;
const admin = scenarios.admin;
const sampler = @embedFile("sandboxed_plugin_sampler");
const plugin_path = "/admin/settings/plugins/sampler";
const notes_path = plugin_path ++ "/data/type:sampler.sample_note";

fn count_of(body: []const u8, needle: []const u8) u32 {
    std.debug.assert(needle.len > 0);

    return @intCast(std.mem.count(u8, body, needle));
}

test "the admin browses a plugin's records a page at a time, and its internal ones" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    _ = try scenarios_remotes.put(&scenario, "sampler.wasm", sampler);
    try scenarios_remotes.enable(&scenario, "sampler");

    var buffer: [128]u8 = undefined;

    for (0..52) |index| {
        // Each create is its own request with its own arena, as a page's would be.
        scenario.harness.fixed.reset();

        const input = try std.fmt.bufPrint(
            &buffer,
            "{{\"type\":\"sampler.sample_note\",\"document\":{{\"note\":\"Pebble {d:0>2}\"}}}}",
            .{index},
        );

        _ = try scenario.call(admin, "record.create", input);
    }

    // A note through sampler's own operation: one more record, and a tally kept inside.
    _ = try scenario.call(admin, "sampler.note", "{\"note\":\"hello\"}");

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const admin_adapter = @import("../../adapters/admin.zig");
    var flow: admin_adapter.Flow = .{
        .inner = undefined,
    };

    flow.inner.init(.{
        .connection = &scenario.harness.fixture.connection,
        .auth = &scenario.harness.auth,
        .io = std.testing.io,
        .sandboxed_plugins = scenario.host.sandboxed_plugins(),
    }, arena_state.allocator());

    const credentials = "email=admin%40example.com&password=correct+horse+battery";
    const signed = try flow.call("POST", "/admin/login", credentials);

    try std.testing.expectEqual(@as(u16, 303), signed.status.code());

    const listed = try flow.call("GET", plugin_path ++ "/data", "");

    try std.testing.expectEqual(.ok, listed.status);
    try std.testing.expect(std.mem.indexOf(u8, listed.body, notes_path ++ "\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, listed.body, "/data/internal:tally\"") != null);

    // 53 notes: 50 on the first page, each opening in the Content editor, then the rest.
    const first = try flow.call("GET", notes_path, "");

    try std.testing.expectEqual(.ok, first.status);
    try std.testing.expect(std.mem.indexOf(u8, first.body, "of 53") != null);
    try std.testing.expect(std.mem.indexOf(u8, first.body, notes_path ++ "?offset=50") != null);
    try std.testing.expect(std.mem.indexOf(u8, first.body, "Back to sampler data") != null);
    try std.testing.expect(count_of(first.body, "href=\"/admin/content/") >= 50);

    const second = try flow.call("GET", notes_path ++ "?offset=50", "");

    try std.testing.expectEqual(.ok, second.status);
    // A header row and the page's rows.
    try std.testing.expectEqual(51, count_of(first.body, "<tr "));
    try std.testing.expectEqual(4, count_of(second.body, "<tr "));
    try std.testing.expect(std.mem.indexOf(u8, second.body, notes_path ++ "?offset=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, second.body, "?offset=100") == null);

    // Each note on one page, never on both.
    for (0..52) |index| {
        const note = try std.fmt.bufPrint(&buffer, "Pebble {d:0>2}", .{index});
        const on_first = std.mem.indexOf(u8, first.body, note) != null;
        const on_second = std.mem.indexOf(u8, second.body, note) != null;

        try std.testing.expect(on_first != on_second);
    }

    // Internal records have no editor: rows, never links.
    const tallies = try flow.call("GET", plugin_path ++ "/data/internal:tally", "");

    try std.testing.expectEqual(.ok, tallies.status);
    try std.testing.expect(std.mem.indexOf(u8, tallies.body, "<table") != null);
    try std.testing.expect(std.mem.indexOf(u8, tallies.body, "href=\"/admin/content/") == null);

    const unknown = try flow.call("GET", plugin_path ++ "/data/type:nobody.here", "");

    try std.testing.expect(unknown.status != .ok);
}
