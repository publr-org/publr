//! Whose a plugin's field group is. A group is named `<plugin>` or under it
//! (`<plugin>_<anything>`), and of every plugin, installed or compiled in, whose name it is
//! under, the longest is its plugin: `shop_extra_tag` is `shop_extra`'s, not `shop`'s. So a
//! plugin may not name a group another plugin's name claims, and a plugin may not be added
//! under a name that would claim another plugin's groups.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const model = @import("../../model.zig");
const registry = @import("../../server/registry.zig");
const store = @import("../../store.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;

/// Whether `group` is named under `plugin`: its name, or its name, `_` and the rest
/// (`loyalty_1`, `loyalty_tiers`, as `.register_fields` names them).
pub fn under(plugin: []const u8, group: []const u8) bool {
    std.debug.assert(plugin.len > 0);

    if (std.mem.eql(u8, plugin, group)) {
        return true;
    }

    return group.len > plugin.len + 1 and std.mem.startsWith(u8, group, plugin) and
        group[plugin.len] == '_';
}

/// The plugin, installed or compiled in, with a name longer than `plugin`'s that `group`
/// (under `plugin`) is under too, the longest of them: the group is that plugin's, never
/// `plugin`'s. Null when the group is `plugin`'s own. A slice of `group`.
pub fn taken_by(ctx: *Ctx, plugin: []const u8, group: []const u8) Error!?[]const u8 {
    std.debug.assert(under(plugin, group));
    std.debug.assert(group.len <= model.content_type.handle_len_max);

    var end = group.len;

    // Longest first: the whole name, then each name it holds up to a `_`.
    while (end > plugin.len) : (end -= 1) {
        const at_name = end == group.len or group[end] == '_';

        if (!at_name) {
            continue;
        }

        const longer = group[0..end];

        if (try is_plugin(ctx, longer)) {
            return longer;
        }
    }

    return null;
}

/// The plugin whose group `group` is: of every plugin installed or compiled in it is named
/// under, the one with the longest name. Null for a group no plugin's name claims.
pub fn plugin_of(ctx: *Ctx, group: []const u8) Error!?[]const u8 {
    std.debug.assert(group.len > 0);
    std.debug.assert(group.len <= model.content_type.handle_len_max);

    var end = group.len;

    while (end > 0) : (end -= 1) {
        const at_name = end == group.len or group[end] == '_';

        if (at_name and try is_plugin(ctx, group[0..end])) {
            return group[0..end];
        }
    }

    return null;
}

/// The first group, kept now, another plugin owns that a plugin named `name` would claim
/// once added: a group named `name` or under it whose plugin has a shorter name. Null when
/// none.
pub fn claimed_by_name(ctx: *Ctx, name: []const u8) Error!?Claimed {
    std.debug.assert(name.len > 0);

    if (name.len > model.content_type.handle_len_max) {
        return null;
    }

    const groups = try store.field_groups.named_under(ctx.db, ctx.arena, .custom_fields, name);

    for (groups) |group| {
        std.debug.assert(under(name, group));

        const owner = try plugin_of(ctx, group) orelse continue;

        if (owner.len < name.len) {
            return .{
                .group = group,
                .plugin = owner,
            };
        }
    }

    return null;
}

pub const Claimed = struct {
    group: []const u8,
    plugin: []const u8,
};

/// Whether a plugin named `name` is compiled in or installed.
pub fn is_plugin(ctx: *Ctx, name: []const u8) Error!bool {
    std.debug.assert(name.len > 0);

    inline for (registry.bound_plugins) |Plugin| {
        if (std.mem.eql(u8, Plugin.manifest.name, name)) {
            return true;
        }
    }

    const installable = name.len <= model.sandboxed_plugin.name_len_max and
        model.sandboxed_plugin.valid_name(name);

    if (!installable) {
        return false;
    }

    return store.sandboxed_plugins.installed(ctx.db, name);
}

pub fn install_for_test(ctx: *Ctx, name: []const u8) !void {
    try store.sandboxed_plugins.put(ctx.db, .{
        .name = name,
        .version = "0.1.0",
        .hash = "aa",
        .manifest = "{}",
        .enabled = true,
        .granted = "[]",
        .denied = "[]",
        .grants = "[]",
        .next_version = null,
        .next_hash = null,
        .next_manifest = null,
        .previous_version = null,
        .previous_hash = null,
        .previous_manifest = null,
        .installed_at = 1,
        .updated_at = 1,
    });
}

test "a group is the plugin's with the longest name it is under, its whole name included" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);

    try install_for_test(&system, "zq");
    try std.testing.expectEqual(@as(?[]const u8, null), try taken_by(&system, "zq", "zq_extra"));

    try install_for_test(&system, "zq_extra");
    try std.testing.expectEqualStrings("zq_extra", (try taken_by(&system, "zq", "zq_extra")).?);
    try std.testing.expectEqualStrings("zq_extra", (try taken_by(&system, "zq", "zq_extra_tag")).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try taken_by(&system, "zq", "zq_extras"));
    try std.testing.expectEqual(@as(?[]const u8, null), try taken_by(&system, "zq", "zq"));
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        try taken_by(&system, "zq_extra", "zq_extra_tag"),
    );

    try std.testing.expectEqualStrings("zq_extra", (try plugin_of(&system, "zq_extra_tag")).?);
    try std.testing.expectEqualStrings("zq", (try plugin_of(&system, "zq_extras")).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try plugin_of(&system, "nobody_here"));
}

test "a plugin can't be added under a name that would claim another plugin's groups" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);

    try install_for_test(&system, "zq");

    for ([_][]const u8{ "zq_extra", "zq_extra_tag", "zq_extras", "zq" }) |group| {
        try store.field_groups.put(system.db, system.arena, .custom_fields, group, .{
            .fields = &.{},
        });
    }

    const claimed = (try claimed_by_name(&system, "zq_extra")).?;

    try std.testing.expectEqualStrings("zq_extra", claimed.group);
    try std.testing.expectEqualStrings("zq", claimed.plugin);

    // A name over none of them, and the plugin's own, claim nothing.
    try std.testing.expectEqual(@as(?Claimed, null), try claimed_by_name(&system, "zq_other"));
    try std.testing.expectEqual(@as(?Claimed, null), try claimed_by_name(&system, "zq"));

    // Once the longer one is there its groups are its own: adding it again claims nothing.
    try install_for_test(&system, "zq_extra");
    try std.testing.expectEqual(@as(?Claimed, null), try claimed_by_name(&system, "zq_extra"));
}

test "enabling a plugin refuses a group another plugin's name claims, and keeps that group" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    const plugin_types = @import("../../sdk/plugin/types.zig");
    const custom_fields = @import("../custom_fields.zig");

    var def = custom_fields.Update.example.definition;

    def.handle = "zq_extra";
    def.group.location = &.{.{
        .rules = &.{.{
            .field = "destination",
            .value = "user",
        }},
    }};
    try install_for_test(&system, "zq_extra");
    try plugin_types.apply_group(&system, .{
        .owner = "zq_extra",
        .def = def,
    });

    var other = def;

    other.name = "Taken over";
    try std.testing.expectError(error.Failed, plugin_types.apply_group(&system, .{
        .owner = "zq",
        .def = other,
    }));
    const told = system.failure.?.message;

    try std.testing.expect(std.mem.indexOf(u8, told, "under plugin zq_extra") != null);

    const kept = try registry.SDK.dispatch(&system, custom_fields.Get, .{
        .group = "zq_extra",
    });

    try std.testing.expectEqualStrings(def.name, kept.definition.name);
}
