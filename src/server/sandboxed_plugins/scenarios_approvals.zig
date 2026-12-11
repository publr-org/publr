//! An agent's device enabling a plugin: what it picks at low and medium tiers is granted;
//! a high one waits for its person, who approves it, and only then the plugin holds it.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const registry = @import("../registry.zig");
const scenarios = @import("scenarios.zig");
const scenarios_remotes = @import("scenarios_remotes.zig");
const plugin_operations = @import("../../operations/plugin.zig");
const approval = @import("../../operations/approval.zig");
const store = @import("../../store.zig");

const Scenario = scenarios.Scenario;

fn agent_of(person: []const u8) sdk.Caller {
    std.debug.assert(person.len > 0);

    return .{
        .token = .{
            .id = "t_agent",
            .user_id = person,
            .roles = &.{"admin"},
            .scope = .production,
            .name = "Claude Code on Ada's laptop",
        },
    };
}

fn held(detail: plugin_operations.Detail, key: []const u8) []const u8 {
    std.debug.assert(key.len > 0);
    std.debug.assert(detail.name.len > 0);

    for (detail.requests) |request| {
        if (std.mem.eql(u8, request.key, key)) {
            return @tagName(request.state);
        }
    }

    return "";
}

test "an agent grants what it picks at low tiers; a high one waits for its person" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    _ = try scenarios_remotes.put(&scenario, "jobs.wasm", @embedFile("sandboxed_plugin_jobs"));

    const system = scenario.ctx(.system);
    const arena = scenario.harness.fixed.allocator();
    const person_id = try store.users.insert(system.db, std.testing.io, arena, .{
        .email = "ada@example.com",
        .display_name = "Ada",
        .password_hash = null,
        .roles = &.{"admin"},
        .now_ms = 1_700_000_000_000,
    });
    const agent = agent_of(person_id);
    const in_person: sdk.Caller = .{
        .user = .{
            .id = person_id,
            .roles = &.{"admin"},
        },
    };
    var device = scenario.ctx(agent);
    const enabled = try registry.SDK.dispatch(&device, plugin_operations.Enable, .{
        .names = &.{"jobs"},
        .grants = &.{
            .{
                .key = "users.read",
                .on = true,
            },
        },
    });
    const detail = enabled.plugins[0];

    try std.testing.expectEqualStrings("granted", held(detail, "users.names"));
    try std.testing.expect(!std.mem.eql(u8, held(detail, "users.read"), "granted"));
    try std.testing.expect(std.mem.startsWith(u8, detail.approval, "/admin/approvals/"));

    const id = detail.approval["/admin/approvals/".len..];

    // Without an id the device reads the one waiting for its person: how Publr asks about
    // an approval made in a branch, where the agent knows no id.
    var looking = scenario.ctx(agent);
    const waiting = try registry.SDK.dispatch(&looking, approval.Get, .{});

    try std.testing.expectEqualStrings(id, waiting.approval.id);
    try std.testing.expectEqualStrings("waiting", waiting.approval.state);

    // The device cannot approve its own ask.
    var again = scenario.ctx(agent);

    try std.testing.expectError(error.Failed, registry.SDK.dispatch(&again, approval.Approve, .{
        .id = id,
    }));

    // Nor grant it another way.
    var granting = scenario.ctx(agent);
    const asked = try registry.SDK.dispatch(&granting, plugin_operations.SetGrant, .{
        .name = "jobs",
        .key = "users.read",
        .on = true,
    });

    try std.testing.expect(!std.mem.eql(u8, held(asked, "users.read"), "granted"));

    // Its person approves: the plugin holds it.
    var person = scenario.ctx(in_person);
    const decided = try registry.SDK.dispatch(&person, approval.Approve, .{
        .id = id,
    });

    try std.testing.expectEqualStrings("approved", decided.approval.state);
    try std.testing.expectEqualStrings("granted", decided.items[0].state);

    var reading = scenario.ctx(.system);
    const after = try registry.SDK.dispatch(&reading, plugin_operations.Get, .{
        .name = "jobs",
    });

    try std.testing.expectEqualStrings("granted", held(after, "users.read"));

    // The plugin's page says who approved it, for which agent.
    const said = (try store.approvals.granted_by(system.db, arena, "jobs", "users.read")).?;

    try std.testing.expectEqualStrings(person_id, said.decided_by);

    // Its person revokes it on the plugin's page: the plugin holds it no more.
    var person_again = scenario.ctx(in_person);

    _ = try registry.SDK.dispatch(&person_again, plugin_operations.Revoke, .{
        .name = "jobs",
        .key = "users.read",
    });

    var reading_again = scenario.ctx(.system);
    const revoked = try registry.SDK.dispatch(&reading_again, plugin_operations.Get, .{
        .name = "jobs",
    });

    try std.testing.expect(!std.mem.eql(u8, held(revoked, "users.read"), "granted"));
}

test "an agent updating a plugin leaves what the new version asks that is high to its person" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    _ = try scenario.install();
    try scenario.temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "greeter-next.wasm",
        .data = @embedFile("sandboxed_plugin_greeter_next"),
    });

    const next = try std.mem.concat(std.testing.allocator, u8, &.{
        scenario.path[0 .. scenario.path.len - "greeter.wasm".len],
        "greeter-next.wasm",
    });
    defer std.testing.allocator.free(next);

    try std.testing.expect((try scenario.add(next)).update);

    const system = scenario.ctx(.system);
    const arena = scenario.harness.fixed.allocator();
    const person_id = try store.users.insert(system.db, std.testing.io, arena, .{
        .email = "ada@example.com",
        .display_name = "Ada",
        .password_hash = null,
        .roles = &.{"admin"},
        .now_ms = 1_700_000_000_000,
    });
    var device = scenario.ctx(agent_of(person_id));
    const updated = try registry.SDK.dispatch(&device, plugin_operations.Update, .{
        .name = "greeter",
    });

    // The new version runs; its new high request waits for the person, never granted.
    try std.testing.expectEqualStrings("0.2.0", updated.version);
    try std.testing.expect(!std.mem.eql(u8, held(updated, "users.read"), "granted"));

    var looking = scenario.ctx(agent_of(person_id));
    const waiting = try registry.SDK.dispatch(&looking, approval.Get, .{});

    try std.testing.expectEqualStrings("users.read", waiting.items[0].key);

    var person = scenario.ctx(.{
        .user = .{
            .id = person_id,
            .roles = &.{"admin"},
        },
    });

    _ = try registry.SDK.dispatch(&person, approval.Approve, .{
        .id = waiting.approval.id,
    });

    var reading = scenario.ctx(.system);
    const after = try registry.SDK.dispatch(&reading, plugin_operations.Get, .{
        .name = "greeter",
    });

    try std.testing.expectEqualStrings("granted", held(after, "users.read"));
}

test "a person does not allow it: refused, nothing granted" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    _ = try scenarios_remotes.put(&scenario, "jobs.wasm", @embedFile("sandboxed_plugin_jobs"));

    const system = scenario.ctx(.system);
    const arena = scenario.harness.fixed.allocator();
    const person_id = try store.users.insert(system.db, std.testing.io, arena, .{
        .email = "ada@example.com",
        .display_name = "Ada",
        .password_hash = null,
        .roles = &.{"admin"},
        .now_ms = 1_700_000_000_000,
    });
    var device = scenario.ctx(agent_of(person_id));
    const enabled = try registry.SDK.dispatch(&device, plugin_operations.Enable, .{
        .names = &.{"jobs"},
        .grants = &.{
            .{
                .key = "users.read",
                .on = true,
            },
        },
    });
    const id = enabled.plugins[0].approval["/admin/approvals/".len..];
    var person = scenario.ctx(.{
        .user = .{
            .id = person_id,
            .roles = &.{"admin"},
        },
    });
    const decided = try registry.SDK.dispatch(&person, approval.Refuse, .{
        .id = id,
    });

    try std.testing.expectEqualStrings("refused", decided.approval.state);
    try std.testing.expectEqualStrings("refused", decided.items[0].state);

    var reading = scenario.ctx(.system);
    const after = try registry.SDK.dispatch(&reading, plugin_operations.Get, .{
        .name = "jobs",
    });

    try std.testing.expect(!std.mem.eql(u8, held(after, "users.read"), "granted"));
}

test "an agent enabling a plugin leaves every high request it asks to its person, picked or not" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    _ = try scenarios_remotes.put(&scenario, "jobs.wasm", @embedFile("sandboxed_plugin_jobs"));

    const system = scenario.ctx(.system);
    const arena = scenario.harness.fixed.allocator();
    const person_id = try store.users.insert(system.db, std.testing.io, arena, .{
        .email = "ada@example.com",
        .display_name = "Ada",
        .password_hash = null,
        .roles = &.{"admin"},
        .now_ms = 1_700_000_000_000,
    });
    var device = scenario.ctx(agent_of(person_id));
    const enabled = try registry.SDK.dispatch(&device, plugin_operations.Enable, .{
        .names = &.{"jobs"},
    });
    const detail = enabled.plugins[0];

    try std.testing.expectEqualStrings("granted", held(detail, "users.names"));
    try std.testing.expect(!std.mem.eql(u8, held(detail, "users.read"), "granted"));
    try std.testing.expect(std.mem.startsWith(u8, detail.approval, "/admin/approvals/"));
}
