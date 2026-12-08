//! An agent session's mode decides what its agent grants a plugin itself: a new session asks
//! its person everything, and they choose the mode as they approve; Always ask asks even low
//! requests; Full access grants high ones, short of sealed data. Only a person chooses.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const registry = @import("../registry.zig");
const scenarios = @import("scenarios.zig");
const scenarios_remotes = @import("scenarios_remotes.zig");
const plugin_operations = @import("../../operations/plugin.zig");
const approval = @import("../../operations/approval.zig");
const agent_session = @import("../../operations/agent_session.zig");
const store = @import("../../store.zig");

const Scenario = scenarios.Scenario;

const Set = struct {
    scenario: *Scenario,
    person_id: []const u8,

    fn agent(set: *const Set, session: []const u8) sdk.Caller {
        std.debug.assert(set.person_id.len > 0);

        return .{
            .token = .{
                .id = "t_agent",
                .user_id = set.person_id,
                .roles = &.{"admin"},
                .scope = .production,
                .name = "Claude Code on Ada's laptop",
                .session = session,
            },
        };
    }

    fn person(set: *const Set) sdk.Caller {
        std.debug.assert(set.person_id.len > 0);

        return .{
            .user = .{
                .id = set.person_id,
                .roles = &.{"admin"},
            },
        };
    }

    /// The agent enables `jobs` in `session`, asking for `users.read` as well.
    fn enable(set: *const Set, session: []const u8) !plugin_operations.Detail {
        std.debug.assert(session.len > 0);

        var device = set.scenario.ctx(set.agent(session));
        const enabled = try registry.SDK.dispatch(&device, plugin_operations.Enable, .{
            .names = &.{"jobs"},
            .grants = &.{
                .{
                    .key = "users.read",
                    .on = true,
                },
            },
        });

        return enabled.plugins[0];
    }

    /// The session kept with `mode` chosen by its person, as their approval would.
    fn chosen(set: *const Set, session: []const u8, mode: []const u8) !void {
        std.debug.assert(session.len > 0 and mode.len > 0);

        const system = set.scenario.ctx(.system);

        try store.agent_sessions.keep(system.db, .{
            .id = session,
            .user_id = set.person_id,
            .device_id = "t_agent",
            .device_name = "Claude Code on Ada's laptop",
        }, 1);

        var choosing = set.scenario.ctx(set.person());

        _ = try registry.SDK.dispatch(&choosing, agent_session.SetMode, .{
            .session = session,
            .mode = mode,
        });
    }
};

fn begin(scenario: *Scenario) !Set {
    _ = try scenarios_remotes.put(scenario, "jobs.wasm", @embedFile("sandboxed_plugin_jobs"));

    const system = scenario.ctx(.system);
    const arena = scenario.harness.fixed.allocator();
    const person_id = try store.users.insert(system.db, std.testing.io, arena, .{
        .email = "ada@example.com",
        .display_name = "Ada",
        .password_hash = null,
        .roles = &.{"admin"},
        .now_ms = 1_700_000_000_000,
    });

    std.debug.assert(person_id.len > 0);

    return .{
        .scenario = scenario,
        .person_id = person_id,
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

fn granted(set: *const Set, key: []const u8) !bool {
    var reading = set.scenario.ctx(.system);
    const detail = try registry.SDK.dispatch(&reading, plugin_operations.Get, .{
        .name = "jobs",
    });

    return std.mem.eql(u8, held(detail, key), "granted");
}

test "a new session asks its person everything; approving chooses its mode" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    const set = try begin(&scenario);
    const detail = try set.enable("window-1");

    // Not even the low request is granted before its person chose a mode.
    try std.testing.expect(!std.mem.eql(u8, held(detail, "users.names"), "granted"));
    try std.testing.expect(!std.mem.eql(u8, held(detail, "users.read"), "granted"));

    var looking = scenario.ctx(set.agent("window-1"));
    const waiting = try registry.SDK.dispatch(&looking, approval.Get, .{});

    try std.testing.expect(waiting.choose_mode);
    try std.testing.expectEqualStrings(waiting.path, detail.approval);
    try std.testing.expectEqualStrings("window-1", waiting.approval.session_id);
    try std.testing.expectEqual(@as(usize, 2), waiting.items.len);
    try std.testing.expectEqualStrings("low", waiting.items[0].tier);
    try std.testing.expectEqualStrings("high", waiting.items[1].tier);

    // Another window of the same device has nothing waiting.
    var other = scenario.ctx(set.agent("window-2"));

    try std.testing.expectError(error.NotFound, registry.SDK.dispatch(&other, approval.Get, .{}));

    // A device never chooses its own mode.
    var device = scenario.ctx(set.agent("window-1"));

    try std.testing.expectError(error.Failed, registry.SDK.dispatch(&device, approval.Approve, .{
        .id = waiting.approval.id,
        .mode = "full_access",
    }));

    var person = scenario.ctx(set.person());
    const decided = try registry.SDK.dispatch(&person, approval.Approve, .{
        .id = waiting.approval.id,
        .mode = "full_access",
    });

    try std.testing.expectEqualStrings("approved", decided.approval.state);
    try std.testing.expect(!decided.choose_mode);
    try std.testing.expect(try granted(&set, "users.names"));
    try std.testing.expect(try granted(&set, "users.read"));

    var listing = scenario.ctx(set.person());
    const listed = try registry.SDK.dispatch(&listing, agent_session.Sessions, .{});

    try std.testing.expectEqual(@as(u32, 1), listed.total);
    try std.testing.expectEqualStrings("full_access", listed.sessions[0].mode);
    try std.testing.expectEqualStrings(set.person_id, listed.sessions[0].chosen_by);
}

test "Full access grants what its agent picks; Always ask asks even a low one" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    const set = try begin(&scenario);

    try set.chosen("full", "full_access");

    const full = try set.enable("full");

    try std.testing.expectEqualStrings("granted", held(full, "users.names"));
    try std.testing.expectEqualStrings("granted", held(full, "users.read"));
    try std.testing.expectEqualStrings("", full.approval);

    // Switched off and enabled again in an Always ask session: the low one waits too.
    var system = scenario.ctx(.system);

    _ = try registry.SDK.dispatch(&system, plugin_operations.Revoke, .{
        .name = "jobs",
        .key = "users.read",
    });
    try set.chosen("careful", "always_ask");

    var device = scenario.ctx(set.agent("careful"));
    const asked = try registry.SDK.dispatch(&device, plugin_operations.SetGrant, .{
        .name = "jobs",
        .key = "users.read",
        .on = true,
    });

    try std.testing.expect(!std.mem.eql(u8, held(asked, "users.read"), "granted"));
    try std.testing.expect(std.mem.startsWith(u8, asked.approval, "/admin/approvals/"));

    // Its person refuses: nothing is granted, and the session keeps its mode.
    var person = scenario.ctx(set.person());
    const refused = try registry.SDK.dispatch(&person, approval.Refuse, .{
        .id = asked.approval["/admin/approvals/".len..],
    });

    try std.testing.expectEqualStrings("refused", refused.approval.state);
    try std.testing.expect(!try granted(&set, "users.read"));
    try std.testing.expect(!refused.choose_mode);
}

test "Full access still asks for sealed data; a mode is a person's and its device's own" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    const set = try begin(&scenario);

    try set.chosen("full", "full_access");

    var device = scenario.ctx(set.agent("full"));
    const decrypt: @import("../../model.zig").sandboxed_plugin.Request = .{
        .key = "encryption.decrypt",
        .sentence = "Decrypt sensitive data with a passkey",
        .reason = "Reads patients' notes",
        .tier = .high,
    };
    const fetch: @import("../../model.zig").sandboxed_plugin.Request = .{
        .key = "http.fetch",
        .sentence = "Send requests to other servers",
        .reason = "Downloads prices",
        .tier = .high,
    };

    try std.testing.expect(try agent_session.asks_person(&device, decrypt));
    try std.testing.expect(!try agent_session.asks_person(&device, fetch));

    // A device cannot choose a mode, even its own session's.
    var choosing = scenario.ctx(set.agent("full"));

    try std.testing.expectError(error.Failed, registry.SDK.dispatch(
        &choosing,
        agent_session.SetMode,
        .{
            .session = "full",
            .mode = "always_ask",
        },
    ));

    // Another device naming this session gets nothing of what was chosen for it.
    var stranger_caller = set.agent("full");

    stranger_caller.token.id = "t_other";

    var stranger = scenario.ctx(stranger_caller);

    try std.testing.expectError(error.Denied, agent_session.asks_person(&stranger, fetch));

    // A mode this release cannot read is refused, never taken for one it knows.
    const system = scenario.ctx(.system);

    try system.db.exec("UPDATE agent_sessions SET mode = 'everything' WHERE id = 'full'");

    var unreadable = scenario.ctx(set.agent("full"));

    try std.testing.expectError(error.Invalid, agent_session.asks_person(&unreadable, fetch));
}
