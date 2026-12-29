//! A plugin added and never enabled (its first enable refused, or not asked for yet): said as
//! `new`, and another module takes its place instead of waiting as its next version.
const std = @import("std");
const plugin_operations = @import("../../operations/plugin.zig");
const registry = @import("../registry.zig");
const scenarios = @import("scenarios.zig");

const Scenario = scenarios.Scenario;

fn detail(scenario: *Scenario) !plugin_operations.Detail {
    var system = scenario.ctx(.system);

    return registry.SDK.dispatch(&system, plugin_operations.Get, .{
        .name = "greeter",
    });
}

/// The greeter's 0.2.0 beside its 0.1.0; its path, the caller's to free.
fn next_module(scenario: *Scenario) ![]const u8 {
    std.debug.assert(std.mem.endsWith(u8, scenario.path, "greeter.wasm"));

    try scenario.temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "greeter-next.wasm",
        .data = @embedFile("sandboxed_plugin_greeter_next"),
    });

    return std.mem.concat(std.testing.allocator, u8, &.{
        scenario.path[0 .. scenario.path.len - "greeter.wasm".len],
        "greeter-next.wasm",
    });
}

test "never enabled, a plugin's next module takes its place as new" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    const next = try next_module(&scenario);
    defer std.testing.allocator.free(next);

    try std.testing.expect(!(try scenario.add(scenario.path)).update);

    const added = try detail(&scenario);

    try std.testing.expect(added.new and !added.enabled);

    const again = try scenario.add(next);

    try std.testing.expect(!again.update and !again.restored);

    const replaced = try detail(&scenario);

    try std.testing.expect(replaced.new);
    try std.testing.expectEqualStrings("0.2.0", replaced.version);
    try std.testing.expect(replaced.update == null and replaced.previous == null);
}

test "never enabled and its module missing, the same module makes it new again" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    _ = try scenario.add(scenario.path);
    scenario.host.files.remove((try detail(&scenario)).hash);
    try std.testing.expect(!(try scenario.add(scenario.path)).restored);

    const back = try detail(&scenario);

    try std.testing.expect(back.new and !back.module_missing);
}

test "enabled once, a plugin is not new again: disabled, its next module waits" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    const next = try next_module(&scenario);
    defer std.testing.allocator.free(next);

    try std.testing.expect(!(try scenario.install()).new);

    var stopping = scenario.ctx(.system);

    _ = try registry.SDK.dispatch(&stopping, plugin_operations.Disable, .{
        .names = &.{"greeter"},
    });

    const disabled = try detail(&scenario);

    try std.testing.expect(!disabled.new and !disabled.enabled);
    try std.testing.expect((try scenario.add(next)).update);
    try std.testing.expectEqualStrings("0.1.0", (try detail(&scenario)).version);
}
