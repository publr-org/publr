//! A query over a type an installed plugin's hook on `record.list` hears: its records are
//! read through the operation itself, the hook running, and answer as without the hook.
const std = @import("std");
const registry = @import("../registry.zig");
const records = @import("../../operations/record.zig");
const scenarios = @import("scenarios.zig");
const scenarios_remotes = @import("scenarios_remotes.zig");

const Scenario = scenarios.Scenario;
const admin = scenarios.admin;

test "a query over a type a hook on record.list hears reads through the list, same answers" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    _ = try scenario.install();
    _ = try scenario.call(admin, "greeter.greet", "{\"note\":\"hi\"}");
    _ = try scenario.call(admin, "greeter.greet", "{\"note\":\"again\"}");

    const listing = "{\"query\":\"*[_type == \\\"greeter.salutation\\\"] | " ++
        "order(note asc){ note }\"}";
    const counting = "{\"query\":\"count(*[_type == \\\"greeter.salutation\\\"])\"}";
    const listed = try scenario.call(admin, "record.query", listing);
    const counted = try scenario.call(admin, "record.query", counting);

    try std.testing.expect(contains(listed, "[{\"note\":\"again\"},{\"note\":\"hi\"}]"));
    try std.testing.expect(contains(counted, "\"result\":2"));

    var before = scenario.ctx(admin);

    try std.testing.expect(!registry.SDK.hooked(&before, records.List, "greeter.salutation"));

    // The sampler adds a column to greeter's lists: a hook on `record.list` about its type.
    const sampler = @embedFile("sandboxed_plugin_sampler");

    _ = try scenarios_remotes.put(&scenario, "sampler.wasm", sampler);
    try scenarios_remotes.enable(&scenario, "sampler");

    var after = scenario.ctx(admin);

    try std.testing.expect(registry.SDK.hooked(&after, records.List, "greeter.salutation"));

    const hooked_listed = try scenario.call(admin, "record.query", listing);
    const hooked_counted = try scenario.call(admin, "record.query", counting);

    try std.testing.expectEqualStrings(listed, hooked_listed);
    try std.testing.expectEqualStrings(counted, hooked_counted);
}

fn contains(text: []const u8, part: []const u8) bool {
    return std.mem.indexOf(u8, text, part) != null;
}
