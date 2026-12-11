//! An installed plugin's names where the whole site shares names, checked as it is added and
//! each time it is enabled, as a compiled-in plugin's are when it is built
//! (`sdk/plugin/owned_names.zig`): each under the plugin's name, none under a longer
//! plugin's, and the plugin's own name claiming none of another's.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const registry = @import("../../server/registry.zig");
const owned_name = @import("../../model/owned_name.zig");
const sandboxed_plugin = @import("../../model/sandboxed_plugin.zig");
const owned_names = @import("../../sdk/plugin/owned_names.zig");
const claims = @import("../custom_fields/claims.zig");
const sign_in = @import("../../model/sign_in.zig");
const sign_in_providers = @import("../identity/providers.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const Kind = owned_name.Kind;
const Named = owned_names.Named;
const Manifest = sandboxed_plugin.Manifest;

/// Every name `manifest` registers in a space the site shares.
pub fn of(arena: std.mem.Allocator, manifest: *const Manifest) error{OutOfMemory}![]const Named {
    std.debug.assert(manifest.name.len > 0);

    var list: std.ArrayList(Named) = .empty;

    for (manifest.roles) |declared| {
        try list.append(arena, named(.role, declared.name));
    }

    for (manifest.user_types) |declared| {
        try list.append(arena, named(.user_type, declared.name));
    }

    for (manifest.secrets) |declared| {
        try list.append(arena, named(.secret, declared.name));
    }

    for (manifest.dimensions) |declared| {
        try list.append(arena, named(.dimension, declared.name));
        try list.append(arena, named(.dimension_param, if (declared.param.len > 0)
            declared.param
        else
            declared.name));
        try list.append(arena, named(.field_option, declared.field.name));

        if (declared.read.name.len > 0) {
            try list.append(arena, named(.read_option, declared.read.name));
        }
    }

    for (manifest.providers) |registered| {
        try list.append(arena, named(.provider, registered.name));
    }

    for (manifest.content_types) |def| {
        if (def.url.len > 0) {
            try list.append(arena, named(.url, def.url));
        }
    }

    for (manifest.request.query) |name| {
        try list.append(arena, named(.query, name));
    }

    for (manifest.request.cookies) |name| {
        try list.append(arena, named(.cookie, name));
    }

    for (manifest.request.redirects) |redirect| {
        try list.append(arena, named(.redirect, redirect.prefix));
    }

    return list.items;
}

fn named(kind: Kind, name: []const u8) Named {
    return .{
        .kind = kind,
        .name = name,
    };
}

/// Why the plugin's names cannot stand, in words, or null.
pub fn problem(ctx: *Ctx, manifest: *const Manifest) Error!?[]const u8 {
    std.debug.assert(manifest.name.len > 0);
    std.debug.assert(manifest.name.len <= sandboxed_plugin.name_len_max);

    const plugin = manifest.name;
    const names = try of(ctx.arena, manifest);

    for (names) |one| {
        if (try owned_name.problem(ctx.arena, plugin, one.kind, one.name)) |found| {
            return found;
        }

        if (one.kind == .role and owned_names.core_role(one.name)) {
            return try std.fmt.allocPrint(ctx.arena, "its role `{s}` is core's", .{one.name});
        }

        if (try claimed(ctx, plugin, one)) |other| {
            return try std.fmt.allocPrint(
                ctx.arena,
                "its {s} `{s}` is under plugin {s}'s name, so it would be {s}'s",
                .{ one.kind.words(), one.name, other, other },
            );
        }
    }

    if (try sign_in_taken(ctx, manifest)) |found| {
        return found;
    }

    return claims_others(ctx, plugin);
}

/// A sign-in provider of the plugin's whose name or `/auth/<path>` another plugin's
/// provider, or core's, has already, in words; null when none.
fn sign_in_taken(ctx: *Ctx, manifest: *const Manifest) Error!?[]const u8 {
    std.debug.assert(manifest.name.len > 0);

    if (manifest.sign_in_providers.len == 0) {
        return null;
    }

    for (manifest.sign_in_providers) |declared| {
        for (try sign_in_providers.all(ctx)) |other| {
            const taken = sign_in.clash(declared, other) and
                !std.mem.eql(u8, other.plugin, manifest.name);

            if (taken) {
                return try std.fmt.allocPrint(
                    ctx.arena,
                    "its sign-in provider at /auth/{s} clashes with plugin {s}'s `{s}`",
                    .{ sign_in.path_of(declared), other.plugin, other.name },
                );
            }
        }
    }

    return null;
}

/// The plugin, compiled in or installed, with a name longer than `plugin`'s that `one` is
/// under too: then the name is that plugin's. Null when it is `plugin`'s.
fn claimed(ctx: *Ctx, plugin: []const u8, one: Named) Error!?[]const u8 {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(owned_name.under(plugin, one.kind, one.name));

    var buffer: [64]u8 = undefined;
    const part = owned_name.plugin_part(one.kind, one.name, &buffer);
    const separator = one.kind.separator();
    var end = part.len;

    while (end > plugin.len) : (end -= 1) {
        const at_name = end == part.len or part[end] == separator;

        if (at_name and try claims.is_plugin(ctx, part[0..end])) {
            return try ctx.arena.dupe(u8, part[0..end]);
        }
    }

    return null;
}

/// A name of another plugin, with a shorter name, that `plugin` would claim once added:
/// `shop_extra` added where plugin `shop` has a role `shop_extra_tag`. Null when none.
fn claims_others(ctx: *Ctx, plugin: []const u8) Error!?[]const u8 {
    std.debug.assert(plugin.len > 0);

    for (native_names) |owned| {
        if (try claim_of(ctx.arena, plugin, owned.plugin, owned.named)) |found| {
            return found;
        }
    }

    const sandboxed = ctx.sandboxed_plugins orelse return null;

    for (sandboxed.manifests()) |*other| {
        const shorter = other.name.len < plugin.len and
            std.mem.startsWith(u8, plugin, other.name);

        if (!shorter) {
            continue;
        }

        for (try of(ctx.arena, other)) |one| {
            if (try claim_of(ctx.arena, plugin, other.name, one)) |found| {
                return found;
            }
        }
    }

    return null;
}

fn claim_of(
    arena: std.mem.Allocator,
    plugin: []const u8,
    other: []const u8,
    one: Named,
) error{OutOfMemory}!?[]const u8 {
    std.debug.assert(plugin.len > 0);

    if (other.len >= plugin.len or !owned_name.under(plugin, one.kind, one.name)) {
        return null;
    }

    return try std.fmt.allocPrint(arena, "its name would claim the {s} `{s}`, which is " ++
        "plugin {s}'s", .{ one.kind.words(), one.name, other });
}

const NativeName = struct {
    plugin: []const u8,
    named: Named,
};

/// Every compiled-in plugin's names, read once.
const native_names: []const NativeName = names: {
    var branches = 1000;

    for (registry.bound_plugins) |Plugin| {
        branches += owned_names.branches_of(Plugin);
    }

    @setEvalBranchQuota(branches);

    var list: []const NativeName = &.{};

    for (registry.bound_plugins) |Plugin| {
        for (owned_names.of(Plugin)) |one| {
            list = list ++ &[_]NativeName{.{
                .plugin = Plugin.manifest.name,
                .named = one,
            }};
        }
    }

    const done = list;

    break :names done;
};

test "an installed plugin's names are under its own, and a longer plugin's are that one's" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);

    try claims.install_for_test(&system, "zq_extra");

    var manifest: Manifest = .{
        .name = "zq",
        .version = "0.1.0",
        .summary = "",
        .roles = &.{.{
            .name = "zq_member",
            .label = "Member",
        }},
    };

    try std.testing.expect(try problem(&system, &manifest) == null);

    manifest.roles = &.{.{
        .name = "member",
        .label = "Member",
    }};
    try std.testing.expectEqualStrings(
        "its role `member` is named under the plugin: `zq` or `zq_...`",
        (try problem(&system, &manifest)).?,
    );

    manifest.roles = &.{.{
        .name = "zq_extra_member",
        .label = "Member",
    }};
    try std.testing.expectEqualStrings(
        "its role `zq_extra_member` is under plugin zq_extra's name, so it would be zq_extra's",
        (try problem(&system, &manifest)).?,
    );
}

test "an installed plugin's sign-in provider answers at a path no other provider has" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    var manifest: Manifest = .{
        .name = "zq_auth",
        .version = "0.1.0",
        .summary = "",
        .sign_in_providers = &.{.{
            .name = "zq_auth",
            .path = "zq",
            .label = "Zq",
            .icon = "M0 0h24v24H0z",
            .plugin = "zq_auth",
        }},
    };

    try std.testing.expect(try problem(&system, &manifest) == null);

    manifest.sign_in_providers = &.{.{
        .name = "zq_auth",
        .path = "branch",
        .label = "Zq",
        .icon = "M0 0h24v24H0z",
        .plugin = "zq_auth",
    }};
    try std.testing.expectEqualStrings(
        "its sign-in provider at /auth/branch clashes with plugin branch's `branch`",
        (try problem(&system, &manifest)).?,
    );
}
