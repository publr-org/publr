//! Vaults held by a role, on the test plugin `recruiting`: the first recruiter makes the
//! role's key and gives copies to the others holding the role (administrators too); an
//! applicant's vault is wrapped for the role, so every recruiter opens it and nobody else
//! does. Someone without the role makes no role key, gives no copy and opens nothing.
const std = @import("std");
const registry = @import("../registry.zig");
const sdk = @import("../../sdk.zig");
const scenarios = @import("scenarios.zig");
const scenarios_remotes = @import("scenarios_remotes.zig");
const user = @import("../../operations/user.zig");
const vault = @import("../../operations/vault_people.zig");
const roles = @import("../../operations/vault_roles.zig");
const shapes = @import("../../publr/operations/vault.zig");

const Scenario = scenarios.Scenario;
const recruiting = @embedFile("sandboxed_plugin_recruiting");
const recruiter = "recruiting_recruiter";
const holder = "00112233445566778899aabbccddeeff";

fn person(
    scenario: *Scenario,
    email: []const u8,
    name: []const u8,
    held: []const []const u8,
) !sdk.Caller {
    std.debug.assert(email.len > 0);
    std.debug.assert(name.len > 0);

    var system = scenario.ctx(.system);
    const made = try registry.SDK.dispatch(&system, user.Create, .{
        .email = email,
        .display_name = name,
        .roles = held,
    });
    var ctx = scenario.ctx(.{
        .user = .{
            .id = made.user_id,
            .roles = held,
        },
    });

    _ = try registry.SDK.dispatch(&ctx, vault.SetMyKey, .{
        .public_key = name,
        .locked = "this-browser",
        .credential = "this-browser",
        .salt = "this-browser",
    });

    return .{
        .user = .{
            .id = made.user_id,
            .roles = held,
        },
    };
}

test "a role holds an applicant's vault: every recruiter opens it, nobody else" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    _ = try scenarios_remotes.put(&scenario, "recruiting.wasm", recruiting);
    try scenarios_remotes.enable(&scenario, "recruiting");

    const ann = try person(&scenario, "ann@example.com", "Ann", &.{});
    const rita = try person(&scenario, "rita@example.com", "Rita", &.{recruiter});
    const adam = try person(&scenario, "adam@example.com", "Adam", &.{"admin"});
    const cleo = try person(&scenario, "cleo@example.com", "Cleo", &.{});
    var as_ann = scenario.ctx(ann);
    var as_rita = scenario.ctx(rita);
    var as_adam = scenario.ctx(adam);
    var as_cleo = scenario.ctx(cleo);

    // Ann applies; nobody holding the role has a key yet, so nothing is sealed for it.
    const applied = try registry.SDK.call_json(&as_ann, "recruiting.apply", "{\"name\":\"Ann\"}");
    const id_at = std.mem.indexOf(u8, applied, "\"application\":\"").? + 15;
    const application = std.mem.sliceTo(applied[id_at..], '"');
    const for_role = [_]shapes.Wrap{
        .{
            .user = ann.user.id,
            .wrapped = "vault-for-ann",
        },
        .{
            .role = recruiter,
            .wrapped = "vault-for-role",
        },
    };
    const early = registry.SDK.dispatch(&as_ann, vault.LetIn, .{
        .vault = "recruiting.applications",
        .instance = application,
        .wraps = &for_role,
        .holder = holder,
    });

    try std.testing.expectError(error.Invalid, early);

    // Rita makes the role's key; Cleo, without the role, cannot; a second is a conflict.
    _ = try registry.SDK.dispatch(&as_rita, roles.SetRoleKey, .{
        .role = recruiter,
        .public_key = "role-public",
        .wrapped = "role-for-rita",
    });

    const stranger = registry.SDK.dispatch(&as_cleo, roles.SetRoleKey, .{
        .role = recruiter,
        .public_key = "cleo-public",
        .wrapped = "role-for-cleo",
    });

    try std.testing.expectError(error.Denied, stranger);

    const again = registry.SDK.dispatch(&as_rita, roles.SetRoleKey, .{
        .role = recruiter,
        .public_key = "other-public",
        .wrapped = "other-for-rita",
    });

    try std.testing.expectError(error.Conflict, again);

    // Rita sees the administrator waiting for a copy, never Cleo, and gives Adam one.
    const ritas = try registry.SDK.dispatch(&as_rita, roles.RoleKeys, .{});

    try std.testing.expectEqualStrings("role-public", ritas.roles[0].public_key);
    try std.testing.expectEqualStrings("role-for-rita", ritas.roles[0].wrapped);
    try std.testing.expectEqual(@as(usize, 1), ritas.waiting.len);
    try std.testing.expectEqualStrings(adam.user.id, ritas.waiting[0].user);

    const to_cleo = [_]shapes.Wrap{.{
        .user = cleo.user.id,
        .wrapped = "role-for-cleo",
    }};
    const given_cleo = registry.SDK.dispatch(&as_rita, roles.LetInRole, .{
        .role = recruiter,
        .wraps = &to_cleo,
    });

    try std.testing.expectError(error.Denied, given_cleo);

    const to_adam = [_]shapes.Wrap{.{
        .user = adam.user.id,
        .wrapped = "role-for-adam",
    }};

    _ = try registry.SDK.dispatch(&as_rita, roles.LetInRole, .{
        .role = recruiter,
        .wraps = &to_adam,
    });

    const by_cleo = registry.SDK.dispatch(&as_cleo, roles.LetInRole, .{
        .role = recruiter,
        .wraps = &to_cleo,
    });

    try std.testing.expectError(error.Denied, by_cleo);

    // Ann opens her application's vault for herself and the role.
    const opened = try registry.SDK.dispatch(&as_ann, vault.LetIn, .{
        .vault = "recruiting.applications",
        .instance = application,
        .wraps = &for_role,
        .holder = holder,
    });

    try std.testing.expectEqual(@as(u32, 1), opened.members);

    // Both recruiters open it through the role; Cleo gets nothing.
    for ([_]*sdk.Ctx{ &as_rita, &as_adam }) |recruiter_ctx| {
        const held = try registry.SDK.dispatch(recruiter_ctx, vault.Members, .{
            .vault = "recruiting.applications",
            .instance = application,
        });

        try std.testing.expectEqualStrings(recruiter, held.role);
        try std.testing.expectEqualStrings("vault-for-role", held.role_wrapped);
        try std.testing.expectEqualStrings("", held.wrapped);
    }

    const cleos = registry.SDK.dispatch(&as_cleo, vault.Members, .{
        .vault = "recruiting.applications",
        .instance = application,
    });

    try std.testing.expectError(error.NotFound, cleos);

    // A new key of Rita's drops her copy; Adam still holds one, so the role keeps its key.
    _ = try registry.SDK.dispatch(&as_rita, vault.SetMyKey, .{
        .public_key = "Rita-new",
        .locked = "this-browser",
        .credential = "this-browser",
        .salt = "this-browser",
    });

    const adams = try registry.SDK.dispatch(&as_adam, roles.RoleKeys, .{});

    try std.testing.expect(!adams.roles[0].orphaned);
    try std.testing.expectEqual(@as(usize, 1), adams.waiting.len);
    try std.testing.expectEqualStrings(rita.user.id, adams.waiting[0].user);
}
