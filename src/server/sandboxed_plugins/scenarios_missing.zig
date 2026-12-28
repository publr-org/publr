//! A plugin whose module is gone from this project: said as missing, put back by adding the
//! same module again, or by installing it again from the marketplace, and never done while
//! it is still missing.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const store = @import("../../store.zig");
const catalog = @import("../../operations/ai/catalog.zig");
const market = @import("../../operations/plugin/market.zig");
const plugin_operations = @import("../../operations/plugin.zig");
const registry = @import("../registry.zig");
const scenarios = @import("scenarios.zig");

const Scenario = scenarios.Scenario;
const admin = scenarios.admin;
const greet = "greeter.greet";
const note = "{\"note\":\"hi\"}";

const Environment = struct {
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
};

fn detail(scenario: *Scenario) !plugin_operations.Detail {
    var system = scenario.ctx(.system);

    return registry.SDK.dispatch(&system, plugin_operations.Get, .{
        .name = "greeter",
    });
}

/// The module's file removed, as a move that left it behind; what is loaded runs on until the
/// plugins load again.
fn lose_module(scenario: *Scenario) !void {
    const installed = try detail(scenario);

    std.debug.assert(!installed.module_missing);
    scenario.host.files.remove(installed.hash);
}

test "a missing module is said with its command, and adding it again puts it back" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    _ = try scenario.install();
    try lose_module(&scenario);

    const lost = try detail(&scenario);

    try std.testing.expect(lost.enabled and lost.module_missing);
    try std.testing.expect(std.mem.indexOf(u8, lost.problem, "module is missing") != null);
    try std.testing.expect(std.mem.indexOf(u8, lost.problem, "--name greeter") != null);

    const connection = &scenario.harness.fixture.connection;
    const before = try store.sandboxed_plugins.stamp(connection);
    var system = scenario.ctx(.system);

    system.now_ms += 1;

    const added = try registry.SDK.dispatch(&system, plugin_operations.Add, .{
        .file = scenario.path,
    });

    try std.testing.expect(added.restored and !added.update);

    // What tells a running server, and its worker, to load the plugins again.
    const after = try store.sandboxed_plugins.stamp(connection);

    try std.testing.expect(!std.meta.eql(before, after));
    try scenario.host.load_all(connection);

    const back = try detail(&scenario);

    try std.testing.expect(back.enabled and !back.module_missing);
    try std.testing.expectEqualStrings("", back.problem);
    _ = try scenario.call(admin, greet, note);
    try std.testing.expectError(error.Conflict, scenario.add(scenario.path));
}

test "a disabled plugin's missing module is said too, and comes back disabled" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    _ = try scenario.install();

    var system = scenario.ctx(.system);

    _ = try registry.SDK.dispatch(&system, plugin_operations.Disable, .{
        .names = &.{"greeter"},
    });
    try lose_module(&scenario);

    const lost = try detail(&scenario);

    try std.testing.expect(!lost.enabled and lost.module_missing);
    try std.testing.expect((try scenario.add(scenario.path)).restored);

    const back = try detail(&scenario);

    try std.testing.expect(!back.enabled and !back.module_missing);
}

test "why a plugin does not run is the answer's own words, never the host's memory" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    _ = try scenario.install();

    // As loading one that did not fit leaves it.
    const why = "greeter needs something this Publr lacks";

    try scenario.host.not_loaded.append(scenario.host.translations_arena.allocator(), .{
        .name = "greeter",
        .why = why,
    });

    const stopped = try detail(&scenario);

    try std.testing.expectEqualStrings(why, stopped.problem);
    try std.testing.expect(stopped.problem.ptr != why.ptr);
}

test "installing a plugin whose module is missing fetches it, or says it cannot" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    const installed = try scenario.install();
    const folder = try std.fmt.allocPrintSentinel(
        std.testing.allocator,
        ".zig-cache/tmp/{s}",
        .{scenario.temporary.sub_path},
        0,
    );
    defer std.testing.allocator.free(folder);

    try std.testing.expectEqual(0, Environment.setenv(catalog.variable, folder, 1));
    defer _ = Environment.unsetenv(catalog.variable);

    try lose_module(&scenario);

    var entry: catalog.Entry = .{
        .name = "greeter",
        .label = "Greeter",
        .version = "9.9.9",
        .module = "greeter.wasm",
    };

    // The marketplace has another version alone: nothing is answered as done.
    try std.testing.expectError(error.Failed, install(&scenario, entry));
    try std.testing.expect((try detail(&scenario)).module_missing);

    entry.version = installed.version;
    try install(&scenario, entry);

    const back = try detail(&scenario);

    try std.testing.expect(back.enabled and !back.module_missing);
    try std.testing.expectEqualStrings("", back.problem);
    try std.testing.expectEqualStrings(installed.hash, back.hash);
    _ = try scenario.call(admin, greet, note);
}

fn install(scenario: *Scenario, entry: catalog.Entry) !void {
    var system = scenario.ctx(.system);

    system.job = "install";
    system.now_ms += 1;

    const names = try market.add_and_enable(&system, &.{entry});

    std.debug.assert(names.len == 1);
}
