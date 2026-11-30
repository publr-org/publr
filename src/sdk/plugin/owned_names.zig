//! Every name a plugin registers where the whole site shares names, read from its options
//! and checked to be under the plugin's name (`model/owned_name.zig`): its roles, types of
//! user, secrets, dimensions, sign-in provider, providers, record addresses and what it reads
//! of visitors' requests. And what it renamed (`.renamed`), each new name one it declares.
const std = @import("std");
const plugin_define = @import("bound.zig");
const owned_name = @import("../../model/owned_name.zig");
const role = @import("../../model/role.zig");
const secrets = @import("../../model/secrets.zig");
const identity = @import("../../model/identity.zig");
const user_type = @import("../../model/user_type.zig");
const model_dimension = @import("../../publr/model/dimension.zig");

const Kind = owned_name.Kind;
const Renamed = owned_name.Renamed;

/// One name a plugin registers.
pub const Named = struct {
    kind: Kind,
    name: []const u8,
};

/// The compile-time steps reading one registered name and checking it: its characters, and
/// the names before it it is compared with.
const name_branches = owned_name.name_len_max * 4;

/// The compile-time steps `of` and `renamed_of` may take for `Plugin`: its providers' checks,
/// at most 64 names of each kind, and each renamed name against the rest.
pub fn branches_of(comptime Plugin: type) comptime_int {
    comptime {
        const contract = @import("../contract.zig");
        const Options = @TypeOf(Plugin.options);
        const providers = if (@hasField(Options, "register_providers"))
            Plugin.options.register_providers.len
        else
            0;
        const renamed = if (@hasField(Options, "renamed")) Plugin.options.renamed.len else 0;
        const kinds = @typeInfo(Kind).@"enum".field_names.len;

        // Lists past their limits are refused by name later, never here.
        std.debug.assert(kinds > 0);

        return 1000 + providers * contract.provider_branches +
            (kinds * 64 + renamed * owned_name.renamed_max) * name_branches;
    }
}

/// Every name `Plugin` registers in a space the site shares, in its own words.
pub fn of(comptime Plugin: type) []const Named {
    comptime {
        @setEvalBranchQuota(branches_of(Plugin));
        const contract = @import("../plugin.zig");
        var list: []const Named = &.{};

        std.debug.assert(Plugin.manifest.name.len > 0);

        for (contract.roles_of(Plugin)) |declared| {
            list = list ++ one(.role, declared.name);
        }

        if (plugin_define.has(Plugin, "user_types")) {
            for (plugin_define.get(Plugin, "user_types")) |declared| {
                list = list ++ one(.user_type, declared.name);
            }
        }

        for (@import("secret_define.zig").declared_of(Plugin)) |declared| {
            list = list ++ one(.secret, declared.name);
        }

        list = list ++ dimensions_of(Plugin);

        if (plugin_define.has(Plugin, "sign_in_provider")) {
            const provider = plugin_define.get(Plugin, "sign_in_provider");

            list = list ++ one(.sign_in_provider, provider.name);
        }

        for (@import("../contract.zig").registered_of(Plugin)) |registered| {
            list = list ++ one(.provider, registered.name);
        }

        list = list ++ urls_of(Plugin) ++ requests_of(Plugin);

        const done = list;

        return done;
    }
}

fn one(comptime kind: Kind, comptime name: []const u8) []const Named {
    return &[_]Named{.{
        .kind = kind,
        .name = name,
    }};
}

fn dimensions_of(comptime Plugin: type) []const Named {
    comptime {
        std.debug.assert(Plugin.manifest.name.len > 0);

        var list: []const Named = &.{};

        for (@import("dimensions.zig").of(Plugin)) |dimension| {
            const api = dimension.api;

            list = list ++ one(.dimension, dimension.name) ++
                one(.dimension_param, dimension.param) ++
                one(.field_option, api.field.name);

            if (@hasDecl(api, "read")) {
                list = list ++ one(.read_option, api.read.name);
            }
        }

        const done = list;

        return done;
    }
}

fn urls_of(comptime Plugin: type) []const Named {
    comptime {
        std.debug.assert(Plugin.manifest.name.len > 0);

        var list: []const Named = &.{};

        if (!@hasField(@TypeOf(Plugin.options), "records")) {
            return list;
        }

        for (Plugin.options.records) |Record| {
            if (Record.is_internal or !@hasField(@TypeOf(Record.given), "url")) {
                continue;
            }

            const url: []const u8 = Record.given.url;

            if (url.len > 0) {
                list = list ++ one(.url, url);
            }
        }

        const done = list;

        return done;
    }
}

fn requests_of(comptime Plugin: type) []const Named {
    comptime {
        std.debug.assert(Plugin.manifest.name.len > 0);

        const reads = @import("manifest.zig").request_of(Plugin);
        var list: []const Named = &.{};

        for (reads.query) |name| {
            list = list ++ one(.query, name);
        }

        for (reads.cookies) |name| {
            list = list ++ one(.cookie, name);
        }

        for (reads.redirects) |redirect| {
            list = list ++ one(.redirect, redirect.prefix);
        }

        const done = list;

        return done;
    }
}

/// What the plugin renamed (`.renamed`), each checked: a new name it declares of that kind,
/// an old name that could be one, each old name once.
pub fn renamed_of(comptime Plugin: type) []const Renamed {
    comptime {
        @setEvalBranchQuota(branches_of(Plugin));
        const plugin = Plugin.manifest.name;

        if (!@hasField(@TypeOf(Plugin.options), "renamed")) {
            return &.{};
        }

        const given = listed(Plugin.options.renamed);
        const named = of(Plugin);

        if (given.len > owned_name.renamed_max) {
            @compileError("plugin " ++ plugin ++ ": `.renamed` lists at most 64 names");
        }

        for (given, 0..) |entry, index| {
            const label = "plugin " ++ plugin ++ ": `.renamed` " ++ @tagName(entry.kind) ++
                " `" ++ entry.from ++ "`";

            if (!declares(named, owned_name.kind_of(entry.kind), entry.to)) {
                @compileError(label ++ ": `.to` is a " ++ owned_name.kind_of(entry.kind).words() ++
                    " the plugin declares, not " ++ entry.to);
            }

            if (std.mem.eql(u8, entry.from, entry.to) or !valid_old(entry.kind, entry.from)) {
                @compileError(label ++ ": `.from` is the name it had, written as such a " ++
                    "name is, and not its name now");
            }

            for (given[0..index]) |earlier| {
                if (earlier.kind == entry.kind and std.mem.eql(u8, earlier.from, entry.from)) {
                    @compileError(label ++ " is listed twice");
                }
            }
        }

        return given;
    }
}

/// `.renamed` as written in `define`, `&.{ .{ .kind, .from, .to }, ... }`, as a list.
fn listed(comptime given: anytype) []const Renamed {
    comptime {
        // Too long a list is refused by name in `renamed_of`, after this.
        std.debug.assert(owned_name.renamed_max > 0);

        var list: []const Renamed = &.{};

        for (given) |entry| {
            list = list ++ &[_]Renamed{.{
                .kind = entry.kind,
                .from = entry.from,
                .to = entry.to,
            }};
        }

        const done = list;

        return done;
    }
}

test "`.renamed` reads as written in define" {
    const given = comptime listed(&.{
        .{
            .kind = .role,
            .from = "customer",
            .to = "shop_customer",
        },
        .{
            .kind = .secret,
            .from = "STRIPE_KEY",
            .to = "SHOP_STRIPE_KEY",
        },
    });

    try std.testing.expectEqual(2, given.len);
    try std.testing.expectEqual(.secret, given[1].kind);
    try std.testing.expectEqualStrings("shop_customer", given[0].to);
}

fn declares(comptime named: []const Named, comptime kind: Kind, comptime name: []const u8) bool {
    std.debug.assert(name.len > 0);

    for (named) |each| {
        if (each.kind == kind and std.mem.eql(u8, each.name, name)) {
            return true;
        }
    }

    return false;
}

/// Whether `name` could have been a `kind` name: written as one is, and never core's own.
pub fn valid_old(kind: owned_name.Moved, name: []const u8) bool {
    std.debug.assert(name.len <= 1 << 16);

    return switch (kind) {
        .role => role.valid_name(name) and !core_role(name),
        .user_type => user_type.valid_name(name),
        .secret => secrets.valid_name(name),
        .dimension => model_dimension.valid_name(name),
        .sign_in_provider, .provider => identity.valid_provider(name),
    };
}

/// Whether `name` is one of core's roles, which no plugin declares.
pub fn core_role(name: []const u8) bool {
    std.debug.assert(name.len <= 1 << 16);

    for (role.core) |each| {
        if (std.mem.eql(u8, each.name, name)) {
            return true;
        }
    }

    return false;
}

/// Fails the build when a name the plugin registers is not under its name, or one of
/// core's roles, or `.renamed` does not hold.
pub fn check(comptime Plugin: type) void {
    comptime {
        const plugin = Plugin.manifest.name;

        std.debug.assert(plugin.len > 0);

        for (of(Plugin)) |named| {
            owned_name.check(plugin, named.kind, named.name);

            if (named.kind == .role and core_role(named.name)) {
                @compileError("plugin " ++ plugin ++ ": role `" ++ named.name ++ "` is core's");
            }
        }

        _ = renamed_of(Plugin);
    }
}
