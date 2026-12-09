//! An installed plugin's background work and messages, on the test plugin `sampler`: a run
//! it reports from start to end, a job declared with `.work` reported with no code beyond a
//! step, a message under the bell, read per person; its runs still going stopped when it is
//! turned off.
const std = @import("std");
const registry = @import("../registry.zig");
const store = @import("../../store.zig");
const plugin_operations = @import("../../operations/plugin.zig");
const notification = @import("../../operations/notification.zig");
const scenarios = @import("scenarios.zig");
const scenarios_remotes = @import("scenarios_remotes.zig");

const Scenario = scenarios.Scenario;
const admin = scenarios.admin;
const module = @embedFile("sandboxed_plugin_sampler");

fn install(scenario: *Scenario) !void {
    std.debug.assert(module.len > 0);

    _ = try scenarios_remotes.put(scenario, "sampler.wasm", module);
    try scenarios_remotes.enable(scenario, "sampler");
}

/// The newest run, as kept.
fn newest(scenario: *Scenario) !store.background_work.Run {
    std.debug.assert(scenario.path.len > 0);

    const arena = scenario.harness.fixed.allocator();
    const runs = try store.background_work.list(&scenario.harness.fixture.connection, arena, 0, 1);

    try std.testing.expectEqual(@as(usize, 1), runs.len);

    return runs[0];
}

test "an installed plugin reports its own run, start to end, shown to whoever started it" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    try install(&scenario);
    _ = try scenario.call(admin, "sampler.work", "{}");

    const run = try newest(&scenario);

    try std.testing.expectEqualStrings("Counting to three", run.label);
    try std.testing.expectEqualStrings("sampler", run.owner);
    try std.testing.expectEqualStrings("u_admin", run.for_person);
    // One item failed: it ends failed, whatever it said.
    try std.testing.expectEqualStrings("failed", run.state);
    try std.testing.expectEqual(@as(i64, 3), run.done);
    try std.testing.expectEqual(@as(i64, 1), run.failed);

    // Nobody but the plugin reports on it.
    const id = try std.fmt.allocPrint(scenario.harness.fixed.allocator(), "{{\"id\":{d}}}", .{
        run.id,
    });

    try std.testing.expectError(error.NotFound, scenario.call(.system, "work.finish", id));
}

test "a job declared with .work is a run from when it is queued; a message comes with it" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    try install(&scenario);
    _ = try scenario.call(admin, "sampler.later", "{\"note\":\"Call Ada\"}");

    const queued = try newest(&scenario);

    try std.testing.expectEqualStrings("Writing a note", queued.label);
    try std.testing.expectEqualStrings("running", queued.state);
    try std.testing.expectEqualStrings("u_admin", queued.for_person);

    // The message is unread for the person until they read it.
    var reading = scenario.ctx(admin);
    const shown = try registry.SDK.dispatch(&reading, notification.Now, .{});

    try std.testing.expect(shown.unread >= 1);

    const message = for (shown.notifications) |one| {
        if (std.mem.eql(u8, one.kind, "message")) {
            break one;
        }
    } else {
        return error.TestExpectedEqual;
    };

    try std.testing.expectEqualStrings("A note is on its way", message.title);
    try std.testing.expectEqualStrings("sampler", message.owner);
    try std.testing.expect(message.unread);

    var marking = scenario.ctx(admin);

    marking.now_ms += 1;
    _ = try registry.SDK.dispatch(&marking, notification.Read, .{});

    var again = scenario.ctx(admin);

    again.now_ms += 1;

    const read = try registry.SDK.dispatch(&again, notification.Now, .{});

    try std.testing.expectEqual(@as(u32, 0), read.unread);

    // The job runs: it steps its run, and the run ends done.
    var worker = scenario.ctx(.system);

    _ = try registry.SDK.jobs.drain(&worker, 8);

    const ran = try newest(&scenario);

    try std.testing.expectEqual(queued.id, ran.id);
    try std.testing.expectEqualStrings("done", ran.state);
    try std.testing.expectEqual(@as(i64, 1), ran.done);
}

test "a plugin turned off has its runs still going stopped" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    try install(&scenario);
    _ = try scenario.call(admin, "sampler.later", "{\"note\":\"Call Ada\"}");

    var disabling = scenario.ctx(.system);

    _ = try registry.SDK.dispatch(&disabling, plugin_operations.Disable, .{
        .names = &.{"sampler"},
    });

    const stopped = try newest(&scenario);

    try std.testing.expectEqualStrings("stopped", stopped.state);
}
