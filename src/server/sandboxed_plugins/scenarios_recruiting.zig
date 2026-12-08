//! Vaults held by a role, on the test plugin `recruiting`: the first recruiter makes the
//! role's key and gives copies to the others holding the role (administrators too); an
//! applicant's vault is wrapped for the role, so every recruiter opens it and nobody else
//! does. Someone without the role makes no role key, gives no copy and opens nothing; who
//! loses the role gets nothing more, and the role's key is replaced with every vault resealed.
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
    });

    return .{
        .user = .{
            .id = made.user_id,
            .roles = held,
        },
    };
}

/// A key's id as the server works it out: the first 16 bytes of its SHA-256, hex.
fn key_of(public_key: []const u8) [32]u8 {
    std.debug.assert(public_key.len > 0);

    var digest: [32]u8 = undefined;

    std.crypto.hash.sha2.Sha256.hash(public_key, &digest, .{});

    return std.fmt.bytesToHex(digest[0..16].*, .lower);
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
            .key = &key_of("Ann"),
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
        .key = &key_of("Rita"),
    });

    const stranger = registry.SDK.dispatch(&as_cleo, roles.SetRoleKey, .{
        .role = recruiter,
        .public_key = "cleo-public",
        .wrapped = "role-for-cleo",
        .key = &key_of("Cleo"),
    });

    try std.testing.expectError(error.Denied, stranger);

    const again = registry.SDK.dispatch(&as_rita, roles.SetRoleKey, .{
        .role = recruiter,
        .public_key = "other-public",
        .wrapped = "other-for-rita",
        .key = &key_of("Rita"),
    });

    try std.testing.expectError(error.Conflict, again);

    // Rita sees the administrator waiting for a copy, never Cleo, and gives Adam one.
    const ritas = try registry.SDK.dispatch(&as_rita, roles.RoleKeys, .{
        .key = &key_of("Rita"),
    });

    try std.testing.expectEqualStrings("role-public", ritas.roles[0].public_key);
    try std.testing.expectEqualStrings("role-for-rita", ritas.roles[0].wrapped);
    try std.testing.expectEqual(@as(usize, 1), ritas.waiting.len);
    try std.testing.expectEqualStrings(adam.user.id, ritas.waiting[0].user);

    const to_cleo = [_]shapes.Wrap{.{
        .user = cleo.user.id,
        .key = &key_of("Cleo"),
        .wrapped = "role-for-cleo",
    }};
    const given_cleo = registry.SDK.dispatch(&as_rita, roles.LetInRole, .{
        .role = recruiter,
        .wraps = &to_cleo,
    });

    try std.testing.expectError(error.Denied, given_cleo);

    const to_adam = [_]shapes.Wrap{.{
        .user = adam.user.id,
        .key = &key_of("Adam"),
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

    // Rita's second browser keeps her first copy and waits for one of its own.
    _ = try registry.SDK.dispatch(&as_rita, vault.SetMyKey, .{
        .public_key = "Rita-second",
    });

    const adams = try registry.SDK.dispatch(&as_adam, roles.RoleKeys, .{
        .key = &key_of("Adam"),
    });

    try std.testing.expect(!adams.roles[0].orphaned);
    try std.testing.expectEqual(@as(usize, 1), adams.waiting.len);
    try std.testing.expectEqualStrings(rita.user.id, adams.waiting[0].user);
    try std.testing.expectEqualStrings(&key_of("Rita-second"), adams.waiting[0].key);

    // Rita loses the role: she gets nothing through it, and the role needs a new key.
    const system = scenario.ctx(.system);

    try @import("../../store.zig").user_roles.set(system.db, rita.user.id, &.{});

    var as_former = scenario.ctx(.{
        .user = .{
            .id = rita.user.id,
            .roles = &.{},
        },
    });
    const formers = try registry.SDK.dispatch(&as_former, roles.RoleKeys, .{
        .key = &key_of("Rita"),
    });

    try std.testing.expectEqualStrings("", formers.roles[0].wrapped);
    try std.testing.expectError(error.NotFound, registry.SDK.dispatch(&as_former, vault.Members, .{
        .vault = "recruiting.applications",
        .instance = application,
    }));

    const rotating = try registry.SDK.dispatch(&as_adam, roles.RoleKeys, .{
        .key = &key_of("Adam"),
    });

    try std.testing.expect(rotating.roles[0].rotate);

    // Adam's browser seals every vault again for a new key, copies for holders alone.
    const held = try registry.SDK.dispatch(&as_adam, roles.RoleVaults, .{
        .role = recruiter,
    });

    try std.testing.expectEqual(@as(u32, 1), held.left);
    try std.testing.expectEqual(@as(usize, 1), held.holders.len);

    const copies = [_]shapes.Wrap{.{
        .user = adam.user.id,
        .key = &key_of("Adam"),
        .wrapped = "new-role-for-adam",
    }};
    const none: []const shapes.RoleVault = &.{};

    // In steps: the first names the new key and its copies, sealing nothing yet; the vault
    // still opens with the old key until the last step.
    const first = try registry.SDK.dispatch(&as_adam, roles.RotateRole, .{
        .role = recruiter,
        .public_key = "new-role-public",
        .copies = &copies,
        .vaults = none,
    });

    try std.testing.expect(!first.done);
    try std.testing.expectEqual(@as(u32, 1), first.left);

    const meanwhile = try registry.SDK.dispatch(&as_adam, vault.Members, .{
        .vault = "recruiting.applications",
        .instance = application,
        .key = &key_of("Adam"),
    });

    try std.testing.expectEqualStrings("vault-for-role", meanwhile.role_wrapped);

    const elsewhere = registry.SDK.dispatch(&as_adam, roles.RotateRole, .{
        .role = recruiter,
        .public_key = "another-public",
        .vaults = none,
    });

    try std.testing.expectError(error.Conflict, elsewhere);

    const resealed = [_]shapes.RoleVault{.{
        .vault = "recruiting.applications",
        .instance = application,
        .wrapped = "vault-for-new-role",
    }};
    const last = try registry.SDK.dispatch(&as_adam, roles.RotateRole, .{
        .role = recruiter,
        .public_key = "new-role-public",
        .vaults = &resealed,
    });

    try std.testing.expect(last.done);

    const after = try registry.SDK.dispatch(&as_adam, vault.Members, .{
        .vault = "recruiting.applications",
        .instance = application,
        .key = &key_of("Adam"),
    });

    try std.testing.expectEqualStrings("vault-for-new-role", after.role_wrapped);

    const settled = try registry.SDK.dispatch(&as_adam, roles.RoleKeys, .{
        .key = &key_of("Adam"),
    });

    try std.testing.expect(!settled.roles[0].rotate);
    try std.testing.expect(!settled.roles[0].rotating);
    try std.testing.expectEqualStrings("new-role-public", settled.roles[0].public_key);
    try std.testing.expectEqualStrings("new-role-for-adam", settled.roles[0].wrapped);

    // Ann forgets her only browser's key: nothing opens for it any more.
    const forgot = try registry.SDK.dispatch(&as_ann, vault.ForgetMyKey, .{
        .key = &key_of("Ann"),
    });

    try std.testing.expect(forgot.forgotten);
    try std.testing.expectError(error.NotFound, registry.SDK.dispatch(&as_ann, vault.Members, .{
        .vault = "recruiting.applications",
        .instance = application,
    }));
}
