//! What is kept of the definitions across requests, while the plugins are loaded again: a kept
//! status or type names what a plugin's manifest holds, which goes with the plugin.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const statuses = @import("../../operations/status.zig");
const records = @import("../../operations/record.zig");
const scenarios_remotes = @import("scenarios_remotes.zig");
const Scenario = @import("scenarios.zig").Scenario;

const admin: sdk.Caller = .{
    .user = .{
        .id = "u_admin",
        .roles = &.{"admin"},
    },
};

/// The type the greeter owns, to which postcard adds a status.
const type_name = "greeter.salutation";
const added_status = "postcard.posted";

/// Both plugins, with definitions kept across requests as `serve` keeps them.
fn started(scenario: *Scenario, definitions: *sdk.DefinitionCache) !void {
    definitions.* = .{};

    _ = try scenario.install();
    _ = try scenarios_remotes.put(
        scenario,
        "postcard.wasm",
        @embedFile("sandboxed_plugin_postcard"),
    );
    try scenarios_remotes.enable(scenario, "postcard");

    definitions.keep(std.testing.allocator);
    definitions.lasting.db = scenario.ctx(.system).db;
    scenario.host.definitions = definitions;

    std.debug.assert(scenario.host.loaded.items.len == 2);
}

/// A request reading every status and the greeter's type, as any list of its records does.
fn read_added(scenario: *Scenario, definitions: *sdk.DefinitionCache) !void {
    std.debug.assert(scenario.host.loaded.items.len == 2);

    var ctx = scenario.ctx(.system);

    definitions.begin(ctx.arena);
    defer definitions.end();

    ctx.definitions = definitions;

    const known = try statuses.known(&ctx);
    const found = statuses.find_in(known, added_status) orelse return error.StatusNotKnown;

    try std.testing.expectEqualStrings(added_status, found.id);

    const row = try records.domain.definition.find(&ctx, type_name) orelse return error.NoType;

    for (row.def.flow.statuses) |status| {
        if (std.mem.eql(u8, status.id, added_status)) {
            return;
        }
    }

    return error.StatusNotInFlow;
}

test "plugins loaded again with no row changed: no kept definition still names the old ones" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    var definitions: sdk.DefinitionCache = undefined;
    try started(&scenario, &definitions);
    defer definitions.deinit();

    try read_added(&scenario, &definitions);
    try std.testing.expect(definitions.lasting_get("statuses:known") != null);
    try std.testing.expect(definitions.lasting_get("record:" ++ type_name) != null);

    try scenario.host.load_all(scenario.ctx(.system).db);

    // Asked before anything reads them: what they named is freed.
    try std.testing.expectEqual(null, definitions.lasting_get("statuses:known"));
    try std.testing.expectEqual(null, definitions.lasting_get("record:" ++ type_name));

    try read_added(&scenario, &definitions);
}

test "the Set up flow asking what the site built anew loads no plugin again" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    _ = try scenario.install();

    const before = scenario.host.loaded.items[0].manifest.name.ptr;

    _ = try scenario.call(admin, "plugin.setup_changed", "{}");

    try std.testing.expectEqual(before, scenario.host.loaded.items[0].manifest.name.ptr);
}
