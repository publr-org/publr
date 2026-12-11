const std = @import("std");
const sdk = @import("../../sdk.zig");
const public = @import("../../publr/operations/identity/providers.zig");
const registry = @import("../../server/registry.zig");
const secret = @import("../secret.zig");
const sign_in = @import("../../model/sign_in.zig");
const secrets = @import("../../model/secrets.zig");
const steps = @import("sign_in_steps.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const Declared = sign_in.Declared;

pub const Offered = public.Offered;

pub const Providers = struct {
    pub const shape = public.Providers;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const open = shape.open;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, _: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.now_ms >= 0);

        return .{
            .providers = try offered(ctx),
        };
    }
};

/// Every declared provider: the built-in plugins', then each installed plugin's that is on,
/// whose steps are its own operations and whose name no provider before it took.
pub fn all(ctx: *const Ctx) Error![]const Declared {
    std.debug.assert(ctx.now_ms >= 0);

    if (ctx.sign_in_stand_in) |stand_in| {
        return stand_in.providers;
    }

    const fixed = registry.sign_in_providers;
    const sandboxed = ctx.sandboxed_plugins orelse return fixed;
    var list: std.ArrayList(Declared) = .empty;

    list.appendSlice(ctx.arena, fixed) catch return error.OutOfMemory;

    for (sandboxed.manifests()) |manifest| {
        for (manifest.sign_in_providers) |declared| {
            if (!installed_fits(manifest.name, declared, list.items)) {
                std.log.warn("plugin {s}: sign-in provider {s} left out", .{
                    manifest.name,
                    declared.name,
                });

                continue;
            }

            list.append(ctx.arena, declared) catch return error.OutOfMemory;
        }
    }

    return list.items;
}

/// An installed plugin's provider is offered only as its own: named by it, its steps its
/// own operations, a name no other provider has, and no second proxy.
fn installed_fits(plugin: []const u8, declared: Declared, before: []const Declared) bool {
    std.debug.assert(plugin.len > 0);

    const ours = std.mem.eql(u8, declared.plugin, plugin) and sign_in.problem(declared) == null;
    const steps_ours = own(plugin, declared.available) and own(plugin, declared.authorize) and
        own(plugin, declared.exchange) and
        own(plugin, if (declared.ask) |asking| asking.send else "") and
        own(plugin, if (declared.browser) |prompt| prompt.options else "") and
        own(plugin, if (declared.from_request) |reading| reading.read else "") and
        own(plugin, if (declared.from_request) |reading| reading.organization_member else "");
    const taken = taken: {
        for (before) |other| {
            if (sign_in.clash(declared, other)) {
                break :taken true;
            }
        }

        break :taken false;
    };
    const second_proxy = declared.from_request != null and sign_in.proxy_of(before) != null;

    return ours and steps_ours and !taken and !second_proxy and before.len < 64;
}

fn own(plugin: []const u8, operation: []const u8) bool {
    std.debug.assert(plugin.len > 0);

    if (operation.len == 0) {
        return true;
    }

    return operation.len > plugin.len + 1 and std.mem.startsWith(u8, operation, plugin) and
        operation[plugin.len] == '.';
}

/// The declared provider of that name, when there is one; none has an empty name.
pub fn find(ctx: *const Ctx, name: []const u8) Error!?Declared {
    std.debug.assert(ctx.now_ms >= 0);

    if (name.len == 0) {
        return null;
    }

    const found = sign_in.find(try all(ctx), name) orelse return null;

    std.debug.assert(std.mem.eql(u8, found.name, name));

    return found.*;
}

/// The declared provider at `/auth/<path>`, when there is one.
pub fn find_path(ctx: *const Ctx, path: []const u8) Error!?Declared {
    std.debug.assert(ctx.now_ms >= 0);

    if (path.len == 0) {
        return null;
    }

    const found = sign_in.find_path(try all(ctx), path) orelse return null;

    return found.*;
}

/// The providers a login page shows a button for, available now: every one but those only a
/// link leads to.
pub fn offered(ctx: *Ctx) Error![]const Offered {
    const declared = try all(ctx);
    const arena = ctx.arena;
    var list: std.ArrayList(Offered) = .empty;

    std.debug.assert(declared.len <= sign_in.providers_max * 8);

    for (declared) |provider| {
        if (sign_in.way_of(provider) == .link or !try available(ctx, provider)) {
            continue;
        }

        const path = std.fmt.allocPrint(arena, "/auth/{s}", .{sign_in.path_of(provider)}) catch {
            return error.OutOfMemory;
        };

        list.append(arena, .{
            .name = provider.name,
            .label = provider.label,
            .icon = provider.icon,
            .path = path,
            .way = @tagName(sign_in.way_of(provider)),
        }) catch return error.OutOfMemory;
    }

    return list.items;
}

/// Every secret its plugin declares is set, and its `available` step, when it has one, says
/// yes. A step that fails says no.
pub fn available(ctx: *Ctx, provider: Declared) Error!bool {
    std.debug.assert(provider.name.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    for (declared_secrets(ctx, provider.plugin)) |declared| {
        if (!try secret.is_set(ctx, declared.name)) {
            return false;
        }
    }

    if (provider.available.len == 0) {
        return true;
    }

    const said = steps.call(ctx, provider, provider.available, steps.public.Offer, .{
        .provider = provider.name,
    }, steps.public.Available) catch |err| {
        std.log.warn("sign-in provider {s}: available failed: {t}", .{ provider.name, err });

        return false;
    };

    return said.available;
}

fn declared_secrets(ctx: *const Ctx, plugin: []const u8) []const secrets.Declared {
    std.debug.assert(plugin.len > 0);

    if (ctx.sign_in_stand_in != null) {
        return &.{};
    }

    if (registry.SDK.compiled_access(plugin)) |access| {
        return access.secrets;
    }

    const sandboxed = ctx.sandboxed_plugins orelse return &.{};

    for (sandboxed.manifests()) |manifest| {
        if (std.mem.eql(u8, manifest.name, plugin)) {
            return manifest.secrets;
        }
    }

    return &.{};
}
