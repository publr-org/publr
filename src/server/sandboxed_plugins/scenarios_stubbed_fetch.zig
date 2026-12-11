//! A job tried on stubbed outside answers (`job.run --fetched`), on the test plugin
//! `courier`, whose `http.fetch` grant waits for approval: the run's fetches answer from the
//! stubs and never leave; other runs still need the grant; only a test site runs one.
const std = @import("std");
const registry = @import("../registry.zig");
const plugin_operations = @import("../../operations/plugin.zig");
const plugin_log = @import("../../operations/plugin/log.zig");
const job_run = @import("../../operations/job_run.zig");
const scenarios = @import("scenarios.zig");
const Json = @import("../../publr/operation.zig").Json;

const Scenario = scenarios.Scenario;
const courier_bytes = @embedFile("sandboxed_plugin_courier");

const forecast = "https://api.example.com/v1/forecast?city=Gdansk";
const answers =
    \\[{"url": "https://api.example.com/v1/forecast*", "status": 203, "body": "{\"temp\":9}"}]
;

/// `courier` added and enabled with its `http.fetch` request left pending, and the answers
/// file beside it; answers the file's path.
fn courier_waiting(scenario: *Scenario) ![]const u8 {
    std.debug.assert(courier_bytes.len > 0);

    const io = std.testing.io;
    const arena = scenario.harness.fixed.allocator();

    try scenario.temporary.dir.writeFile(io, .{
        .sub_path = "courier.wasm",
        .data = courier_bytes,
    });
    try scenario.temporary.dir.writeFile(io, .{
        .sub_path = "forecast.json",
        .data = answers,
    });

    const path = try std.mem.replaceOwned(u8, arena, scenario.path, "greeter", "courier");
    const added = try scenario.add(path);
    var enabling = scenario.ctx(.system);

    _ = try registry.SDK.dispatch(&enabling, plugin_operations.Enable, .{
        .names = &.{added.name},
    });

    return std.mem.replaceOwned(u8, arena, scenario.path, "greeter.wasm", "forecast.json");
}

fn run_stubbed(scenario: *Scenario, url: []const u8, fetched: []const u8, test_site: bool) !void {
    const arena = scenario.harness.fixed.allocator();
    var system = scenario.ctx(.system);

    std.debug.assert(url.len > 0);
    system.test_clock = test_site;
    _ = try registry.SDK.dispatch(&system, job_run.Run, .{
        .job = "courier.deliver",
        .input = try Json.of(arena, .{
            .url = url,
        }),
        .fetched = fetched,
    });
}

/// The worker's pass, on a test site or not; answers how many runs it took.
fn drain(scenario: *Scenario, test_site: bool) !u32 {
    var worker = scenario.ctx(.system);

    std.debug.assert(worker.sandboxed_plugins != null);

    worker.outside.production = false;
    worker.test_clock = test_site;

    return registry.SDK.jobs.drain(&worker, 8);
}

/// Whether `courier`'s log holds a line containing `text`.
fn logged(scenario: *Scenario, text: []const u8) !bool {
    var reading = scenario.ctx(.system);
    const log = try registry.SDK.dispatch(&reading, plugin_log.Log, .{
        .name = "courier",
    });

    std.debug.assert(text.len > 0);

    for (log.lines) |line| {
        if (std.mem.indexOf(u8, line.line, text) != null) {
            return true;
        }
    }

    return false;
}

test "a stubbed run answers its fetches from the file while the grant waits" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    const fetched = try courier_waiting(&scenario);

    try run_stubbed(&scenario, forecast, fetched, true);
    try std.testing.expectEqual(@as(u32, 1), try drain(&scenario, true));
    try std.testing.expect(try logged(&scenario, "Delivered: 203"));
    try std.testing.expect(try logged(&scenario, "api.example.com/v1/forecast 203 stubbed"));

    // An address the file does not name never leaves either: the run fails, naming why.
    try run_stubbed(&scenario, "https://api.example.com/v2/other", fetched, true);
    try std.testing.expectEqual(@as(u32, 1), try drain(&scenario, true));
    try std.testing.expect(try logged(&scenario, "no stub for this address"));
}

test "without stubs the waiting grant still refuses the fetch" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    _ = try courier_waiting(&scenario);

    const input = "{\"url\":\"" ++ forecast ++ "\"}";

    _ = try scenario.call(.system, "courier.send", input);
    try std.testing.expectEqual(@as(u32, 1), try drain(&scenario, true));
    try std.testing.expect(try logged(&scenario, "Not delivered: Denied"));
    try std.testing.expect(!try logged(&scenario, "stubbed"));
}

test "only a test site queues or runs a stubbed run" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    const fetched = try courier_waiting(&scenario);

    try std.testing.expectError(error.Failed, run_stubbed(&scenario, forecast, fetched, false));

    // Queued on a test site, then run where the site is not one: refused, never sent.
    try run_stubbed(&scenario, forecast, fetched, true);
    try std.testing.expectEqual(@as(u32, 1), try drain(&scenario, false));
    try std.testing.expect(try logged(&scenario, "Not delivered: Denied"));
    try std.testing.expect(!try logged(&scenario, "stubbed"));
}

test "a stubbed run is the local operator's alone, with a file that reads as answers" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    const fetched = try courier_waiting(&scenario);
    var admin = scenario.ctx(scenarios.admin);

    admin.test_clock = true;
    try std.testing.expectError(error.Denied, registry.SDK.dispatch(&admin, job_run.Run, .{
        .job = "courier.deliver",
        .fetched = fetched,
    }));

    try scenario.temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "broken.json",
        .data = "[{\"body\": \"no address\"}]",
    });

    const arena = scenario.harness.fixed.allocator();
    const broken = try std.mem.replaceOwned(u8, arena, fetched, "forecast", "broken");

    try std.testing.expectError(error.Invalid, run_stubbed(&scenario, forecast, broken, true));
    try std.testing.expectError(error.Failed, run_stubbed(&scenario, forecast, "missing", true));

    var system = scenario.ctx(.system);

    system.test_clock = true;
    try std.testing.expectError(error.NotFound, registry.SDK.dispatch(&system, job_run.Run, .{
        .job = "courier.nothing",
        .fetched = fetched,
    }));
}
