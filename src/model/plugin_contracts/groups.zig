//! A remote record's field that is not the type's own but a group another plugin registers
//! on it (`.register_fields` placed on `products.variant`): the group is that plugin's, so it
//! is checked against that plugin as the user names it, never against the type's owner,
//! which knows nothing of the plugins extending its records.
const std = @import("std");
const plugin_contracts = @import("../plugin_contracts.zig");
const depends_on = @import("../version_range.zig");
const field_group = @import("../field_group.zig");

const Finding = plugin_contracts.Finding;
const Provider = plugin_contracts.Provider;
const User = plugin_contracts.User;
const UsedField = plugin_contracts.UsedField;

/// How a listed field the type lacks stands among the plugins the user names: a group one of
/// them registers on the type, fitting; a finding against that plugin; or no named plugin's.
pub const Placed = union(enum) {
    fits,
    finding: Finding,
    not_named,
};

/// `wanted`, a field the record type `record` does not declare, as a group registered on it
/// by a plugin the user names. A group of a plugin it only works with that is not there
/// fits: its records read without the group then.
pub fn placed(
    user: User,
    record: []const u8,
    wanted: UsedField,
    providers: []const Provider,
) Placed {
    std.debug.assert(record.len > 0);
    std.debug.assert(wanted.name.len > 0);

    var owner: ?Owner = null;

    for ([_][]const []const u8{ user.depends_on, user.compatible_with }, 0..) |list, index| {
        for (list) |text| {
            if (text.len == 0) {
                continue;
            }

            const named = depends_on.parse(text);
            const registrant = find(providers, named.name);
            const registers = if (registrant) |found|
                registers_on(found, record, wanted.name)
            else
                false;
            const owns = owns_name(named.name, wanted.name);

            if (!registers and !owns) {
                continue;
            }

            const candidate: Owner = .{
                .plugin = named.name,
                .range = named.range,
                .required = index == 0,
                .provider = registrant,
                .registers = registers,
            };

            if (registers) {
                return fit_of(record, wanted, candidate);
            }

            // The longest name that owns it: `shop_extra_tag` is `shop_extra`'s, not `shop`'s.
            if (owner == null or owner.?.plugin.len < candidate.plugin.len) {
                owner = candidate;
            }
        }
    }

    const found = owner orelse return .not_named;

    return fit_of(record, wanted, found);
}

/// The plugin a group belongs to, named by the user, and whether it is there and registers
/// the group on the type.
const Owner = struct {
    plugin: []const u8,
    range: []const u8,
    required: bool,
    provider: ?Provider,
    registers: bool,
};

fn fit_of(record: []const u8, wanted: UsedField, owner: Owner) Placed {
    std.debug.assert(record.len > 0);
    std.debug.assert(owner.plugin.len > 0);

    var found: Finding = .{
        .name = record,
        .kind = .record,
        .plugin = owner.plugin,
        .range = owner.range,
        .required = owner.required,
        .why = .absent,
        .field = wanted.name,
        .holds = wanted.holds,
    };
    const provider = owner.provider orelse {
        return if (owner.required) .{
            .finding = found,
        } else .fits;
    };

    found.version = provider.version;

    if (!depends_on.satisfies(provider.version, owner.range)) {
        found.why = .out_of_range;
        return .{
            .finding = found,
        };
    }

    if (!owner.registers) {
        found.why = .no_field;
        return .{
            .finding = found,
        };
    }

    if (!plugin_contracts.holds_kind(wanted.holds, "group", false)) {
        found.why = .field_kind;
        found.field_kind = "group";
        return .{
            .finding = found,
        };
    }

    return .fits;
}

/// Whether `provider` registers a group named `name` placed on records of `record`.
fn registers_on(provider: Provider, record: []const u8, name: []const u8) bool {
    std.debug.assert(record.len > 0);
    std.debug.assert(name.len > 0);

    for (provider.groups) |group| {
        if (std.mem.eql(u8, group.handle, name) and
            field_group.placed_on_type(group.group, record))
        {
            return true;
        }
    }

    return false;
}

/// Whether a group named `name` is `plugin`'s: its groups are named under it, `plugin` or
/// `plugin_<rest>`.
pub fn owns_name(plugin: []const u8, name: []const u8) bool {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(name.len > 0);

    if (std.mem.eql(u8, plugin, name)) {
        return true;
    }

    return name.len > plugin.len + 1 and std.mem.startsWith(u8, name, plugin) and
        name[plugin.len] == '_';
}

fn find(providers: []const Provider, plugin: []const u8) ?Provider {
    std.debug.assert(plugin.len > 0);

    for (providers) |provider| {
        if (std.mem.eql(u8, provider.plugin, plugin)) {
            return provider;
        }
    }

    return null;
}

const variant_location: field_group.Options = .{
    .location = &.{.{
        .rules = &.{
            .{
                .field = "destination",
                .value = "content",
            },
            .{
                .field = "type",
                .value = "products.variant",
            },
        },
    }},
};

test "a remote record lists a group another plugin it names registers on the type" {
    const products: Provider = .{
        .plugin = "products",
        .version = "0.3.2",
        .operations = &.{},
        .records = &.{.{
            .name = "products.variant",
            .fields = &.{.{
                .name = "sku",
                .kind = "string",
            }},
        }},
    };
    const restaurant: Provider = .{
        .plugin = "restaurant",
        .version = "0.1.0",
        .operations = &.{},
        .groups = &.{.{
            .handle = "restaurant_menu",
            .name = "Menu",
            .fields = &.{},
            .group = variant_location,
        }},
    };
    const listed: plugin_contracts.Used = .{
        .kind = .record,
        .name = "products.variant",
        .fields = &.{
            .{
                .name = "sku",
                .holds = .text,
            },
            .{
                .name = "restaurant_menu",
                .holds = .group,
            },
        },
    };
    var user: User = .{
        .plugin = "kitchen",
        .depends_on = &.{ "products@^0.3", "restaurant@^0.1" },
        .compatible_with = &.{},
        .remotes = &.{listed},
    };
    var out: [4]Finding = undefined;

    try std.testing.expectEqual(@as(u32, 0), plugin_contracts.check(
        user,
        &.{ products, restaurant },
        &out,
    ));

    // Without naming the registering plugin, the group is no field of the type's.
    user.depends_on = &.{"products@^0.3"};
    try std.testing.expectEqual(@as(u32, 1), plugin_contracts.check(
        user,
        &.{ products, restaurant },
        &out,
    ));
    try std.testing.expectEqual(plugin_contracts.Why.no_field, out[0].why);
    try std.testing.expectEqualStrings("products", out[0].plugin);

    // Named but not there: needed, a finding against it; only worked with, it fits.
    user.depends_on = &.{ "products@^0.3", "restaurant@^0.1" };
    try std.testing.expectEqual(@as(u32, 1), plugin_contracts.check(user, &.{products}, &out));
    try std.testing.expectEqual(plugin_contracts.Why.absent, out[0].why);
    try std.testing.expectEqualStrings("restaurant", out[0].plugin);

    user.depends_on = &.{"products@^0.3"};
    user.compatible_with = &.{"restaurant@^0.1"};
    try std.testing.expectEqual(@as(u32, 0), plugin_contracts.check(user, &.{products}, &out));

    // There, out of range, or without that group on the type.
    user.compatible_with = &.{"restaurant@^0.2"};
    try std.testing.expectEqual(@as(u32, 1), plugin_contracts.check(
        user,
        &.{ products, restaurant },
        &out,
    ));
    try std.testing.expectEqual(plugin_contracts.Why.out_of_range, out[0].why);

    var elsewhere = restaurant;
    elsewhere.groups = &.{.{
        .handle = "restaurant_menu",
        .name = "Menu",
        .fields = &.{},
    }};
    user.compatible_with = &.{"restaurant@^0.1"};
    try std.testing.expectEqual(@as(u32, 1), plugin_contracts.check(
        user,
        &.{ products, elsewhere },
        &out,
    ));

    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "restaurant 0.1.0 has no restaurant_menu on products.variant",
        plugin_contracts.describe(out[0], &buffer),
    );
}

test "a group's name is its plugin's: the plugin's own, or under it" {
    try std.testing.expect(owns_name("restaurant", "restaurant"));
    try std.testing.expect(owns_name("restaurant", "restaurant_1"));
    try std.testing.expect(!owns_name("restaurant", "restaurants"));
    try std.testing.expect(!owns_name("restaurant", "restaurant_"));
    try std.testing.expect(!owns_name("shop", "store_shop"));
}
