//! Every name a plugin registers where the whole site shares names, read from its options
//! and checked to be under the plugin's name (`model/owned_name.zig`): its roles, types of
//! user, secrets, dimensions, sign-in provider, providers, record addresses and what it reads
//! of visitors' requests.
const std = @import("std");
const plugin_define = @import("bound.zig");
const owned_name = @import("../../model/owned_name.zig");
const role = @import("../../model/role.zig");

const Kind = owned_name.Kind;

/// One name a plugin registers.
pub const Named = struct {
    kind: Kind,
    name: []const u8,
};

/// The compile-time steps reading one registered name and checking it: its characters, and
/// the names before it it is compared with.
const name_branches = owned_name.name_len_max * 4;

/// The compile-time steps `of` may take for `Plugin`: its providers' checks and at most 64
/// names of each kind.
pub fn branches_of(comptime Plugin: type) comptime_int {
    comptime {
        const contract = @import("../contract.zig");
        const Options = @TypeOf(Plugin.options);
        const providers = if (@hasField(Options, "register_providers"))
            Plugin.options.register_providers.len
        else
            0;
        const kinds = @typeInfo(Kind).@"enum".field_names.len;

        // Lists past their limits are refused by name later, never here.
        std.debug.assert(kinds > 0);

        return 1000 + providers * contract.provider_branches +
            kinds * 64 * name_branches;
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
/// core's roles.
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
    }
}
