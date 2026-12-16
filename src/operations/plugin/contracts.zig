//! The remotes between plugins, checked whenever one changes: enabling a plugin checks what
//! it uses; updating one checks it and every enabled plugin that uses it. A required remote
//! that does not fit refuses the change; an optional one is off (its calls answer
//! `Unavailable`, its hooks don't run) until it fits; `plugin get` says which and why.

const std = @import("std");
const sdk = @import("../../sdk.zig");
const model = @import("../../model.zig");
const store = @import("../../store.zig");
const registry = @import("../../server/registry.zig");
const state = @import("state.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const Manifest = model.sandboxed_plugin.Manifest;
const fit = model.plugin_contracts;

pub const Provider = fit.Provider;

pub const ProvidersOptions = struct {
    /// An update about to land: it stands in for the installed plugin of its name.
    replacing: ?*const Manifest = null,
};

/// What is there now: every compiled-in plugin and every enabled installed one.
pub fn providers(ctx: *Ctx, options: ProvidersOptions) Error![]const fit.Provider {
    const replacing = options.replacing;

    std.debug.assert(ctx.now_ms >= 0);
    var list: std.ArrayList(fit.Provider) = .empty;
    const natives = registry.native_providers(ctx.arena) catch return error.OutOfMemory;

    std.debug.assert(natives.len <= @import("../../sdk/plugin.zig").plugins_max);

    list.appendSlice(ctx.arena, natives) catch return error.OutOfMemory;

    for (try store.sandboxed_plugins.needs(ctx.db, ctx.arena)) |plugin| {
        const stands_in = replacing != null and std.mem.eql(u8, replacing.?.name, plugin.name);

        if (plugin.enabled and !stands_in) {
            list.append(ctx.arena, try provider_of(ctx, plugin.name)) catch {
                return error.OutOfMemory;
            };
        }
    }

    if (replacing) |manifest| {
        try append(ctx.arena, ctx.arena, &list, manifest);
    }

    return list.items;
}

/// An enabled installed plugin as a provider: only what its manifest provides read, in the
/// request's scratch, and only what a provider holds kept, so a loop over every plugin takes
/// the largest one's provided part, never its words and help.
fn provider_of(ctx: *Ctx, name: []const u8) Error!fit.Provider {
    std.debug.assert(name.len > 0);

    const scratch = try ctx.scratch();
    const begun = scratch.mark();
    defer scratch.rewind(begun);

    // Inside a loop already working in the scratch, what is kept would go with the rewind.
    const working = if (scratch.holds(ctx.arena)) ctx.arena else scratch.allocator();
    const text = try store.sandboxed_plugins.provided_of(ctx.db, working, name) orelse {
        return error.NotFound;
    };
    const manifest = try state.parse_provided(working, text);
    const provider = model.sandboxed_plugin.contract_provider(working, &manifest) catch {
        return error.OutOfMemory;
    };

    std.debug.assert(std.mem.eql(u8, provider.plugin, name));

    return copy_sharing(ctx.arena, provider);
}

/// A provider copied to be kept, a shape its operations share copied once.
fn copy_sharing(kept: std.mem.Allocator, provider: fit.Provider) Error!fit.Provider {
    std.debug.assert(provider.plugin.len > 0);
    std.debug.assert(provider.operations.len <= 1 << 16);

    var bare = provider;

    bare.operations = &.{};

    var copied = try model.deep_copy.copy(fit.Provider, kept, bare);
    const operations = try kept.alloc(fit.Provided, provider.operations.len);
    var originals: std.ArrayList([]const model.contract.Node) = .empty;
    var copies: std.ArrayList([]const model.contract.Node) = .empty;

    for (provider.operations, operations) |operation, *made| {
        made.* = .{
            .name = try kept.dupe(u8, operation.name),
            .input = try shared(kept, &originals, &copies, operation.input),
            .output = try shared(kept, &originals, &copies, operation.output),
        };
    }

    copied.operations = operations;

    return copied;
}

fn shared(
    kept: std.mem.Allocator,
    originals: *std.ArrayList([]const model.contract.Node),
    copies: *std.ArrayList([]const model.contract.Node),
    nodes: []const model.contract.Node,
) Error![]const model.contract.Node {
    std.debug.assert(originals.items.len == copies.items.len);
    std.debug.assert(nodes.len <= 1 << 20);

    for (originals.items, copies.items) |original, copy| {
        if (original.ptr == nodes.ptr and original.len == nodes.len) {
            return copy;
        }
    }

    const copy = try model.deep_copy.copy([]const model.contract.Node, kept, nodes);

    try originals.append(kept, nodes);
    try copies.append(kept, copy);

    return copy;
}

/// Refused, in plain words, when a remote the plugin needs does not fit what is there.
pub fn check_user(ctx: *Ctx, manifest: *const Manifest, there: []const fit.Provider) Error!void {
    std.debug.assert(manifest.name.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    return check_fits(ctx, user_of(manifest), there);
}

/// `check_user` for a plugin's user side read already.
fn check_fits(ctx: *Ctx, user: fit.User, there: []const fit.Provider) Error!void {
    std.debug.assert(user.plugin.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    var found: [fit.findings_max]fit.Finding = undefined;
    const count = fit.check(user, there, &found);

    for (found[0..count]) |finding| {
        if (finding.required) {
            var buffer: [256]u8 = undefined;
            const why = fit.describe(finding, &buffer);
            const message = std.fmt.allocPrint(ctx.arena, "{s} can't be enabled: {s}", .{
                user.plugin,
                why,
            }) catch return error.OutOfMemory;

            return ctx.fail(.{
                .name = "ContractMismatch",
                .status = 409,
                .message = message,
            });
        }
    }
}

/// An update of `replacing` checked both ways: what it uses, and every enabled installed
/// plugin that needs it.
pub fn check_update(ctx: *Ctx, replacing: *const Manifest) Error!void {
    std.debug.assert(replacing.name.len > 0);

    const there = try providers(ctx, .{
        .replacing = replacing,
    });

    try check_user(ctx, replacing, there);

    for (try installed_users(ctx, replacing.name)) |user| {
        try check_fits(ctx, user, there);
    }
}

pub const Off = @import("../../publr/operations/plugin/detail.zig").Off;

/// Where the plugin's remotes stand now: what keeps it from being enabled, and which are off.
pub const Standing = struct {
    blocked: []const []const u8,
    off: []const Off,
};

/// The plugin's remotes that do not fit what is there: what `plugin get` shows.
pub fn standing(ctx: *Ctx, manifest: *const Manifest) Error!Standing {
    std.debug.assert(manifest.name.len > 0);

    return standing_among(ctx, manifest, try providers(ctx, .{}));
}

/// `standing` against what is there, read once by a caller showing several plugins.
pub fn standing_among(
    ctx: *Ctx,
    manifest: *const Manifest,
    there: []const fit.Provider,
) Error!Standing {
    std.debug.assert(manifest.name.len > 0);
    std.debug.assert(there.len <= 1 << 16);

    var found: [fit.findings_max]fit.Finding = undefined;
    const count = fit.check(user_of(manifest), there, &found);
    var blocked: std.ArrayList([]const u8) = .empty;
    var off: std.ArrayList(Off) = .empty;

    for (found[0..count]) |finding| {
        const why = try words_of(ctx, finding);

        if (finding.required) {
            blocked.append(ctx.arena, why) catch return error.OutOfMemory;
        } else {
            off.append(ctx.arena, .{
                .name = finding.name,
                .why = why,
            }) catch return error.OutOfMemory;
        }
    }

    return .{
        .blocked = blocked.items,
        .off = off.items,
    };
}

/// The built-in plugins' remotes that are off now, each named `plugin: remote`, and why:
/// what the Built-in tab shows. A built-in plugin always runs, so whatever does not fit is
/// off, whether it needs it or only works with it.
pub fn native_off(ctx: *Ctx) Error![]const Off {
    std.debug.assert(ctx.now_ms >= 0);

    const there = try providers(ctx, .{});
    const users = registry.native_users();
    var found: [fit.findings_max]fit.Finding = undefined;
    var off: std.ArrayList(Off) = .empty;

    std.debug.assert(users.len <= @import("../../sdk/plugin.zig").plugins_max);

    for (users) |user| {
        const count = fit.check(user, there, &found);

        for (found[0..count]) |finding| {
            const named = std.fmt.allocPrint(ctx.arena, "{s}: {s}", .{
                user.plugin,
                finding.name,
            }) catch return error.OutOfMemory;

            off.append(ctx.arena, .{
                .name = named,
                .why = try words_of(ctx, finding),
            }) catch return error.OutOfMemory;
        }
    }

    return off.items;
}

/// What applying an update of `replacing` would do to the other enabled plugins: the ones
/// that need it as it is (they stop the update), and the remotes it would switch off.
pub const Effects = struct {
    stops: []const []const u8,
    switches_off: []const []const u8,
};

pub fn update_effects(ctx: *Ctx, replacing: *const Manifest) Error!Effects {
    std.debug.assert(replacing.name.len > 0);

    const now = try providers(ctx, .{});
    const after = try providers(ctx, .{
        .replacing = replacing,
    });
    var stops: std.ArrayList([]const u8) = .empty;
    var switches_off: std.ArrayList([]const u8) = .empty;
    var found: [fit.findings_max]fit.Finding = undefined;

    var users: std.ArrayList(fit.User) = .empty;

    users.appendSlice(ctx.arena, registry.native_users()) catch return error.OutOfMemory;

    users.appendSlice(ctx.arena, try installed_users(ctx, replacing.name)) catch {
        return error.OutOfMemory;
    };

    for (users.items) |user| {
        const count = fit.check(user, after, &found);

        for (found[0..count]) |finding| {
            if (!fit.remote_on(user, now, finding.name)) {
                continue;
            }

            const why = try words_of(ctx, finding);
            const line = std.fmt.allocPrint(ctx.arena, "{s}: {s}", .{ user.plugin, why }) catch
                return error.OutOfMemory;
            const list = if (finding.required) &stops else &switches_off;

            list.append(ctx.arena, line) catch return error.OutOfMemory;
        }
    }

    return .{
        .stops = stops.items,
        .switches_off = switches_off.items,
    };
}

fn words_of(ctx: *Ctx, finding: fit.Finding) Error![]const u8 {
    var buffer: [256]u8 = undefined;
    const text = fit.describe(finding, &buffer);

    std.debug.assert(finding.name.len > 0);

    return ctx.arena.dupe(u8, text) catch error.OutOfMemory;
}

pub fn user_of(manifest: *const Manifest) fit.User {
    return model.sandboxed_plugin.contract_user(manifest);
}

/// `manifest` added to `list` as a provider: worked out in `working`, kept in `kept`.
pub fn append(
    kept: std.mem.Allocator,
    working: std.mem.Allocator,
    list: *std.ArrayList(fit.Provider),
    manifest: *const Manifest,
) Error!void {
    std.debug.assert(manifest.name.len > 0);

    const provider = model.sandboxed_plugin.contract_provider(working, manifest) catch {
        return error.OutOfMemory;
    };

    std.debug.assert(provider.plugin.len > 0);

    list.append(kept, try model.deep_copy.copy(fit.Provider, kept, provider)) catch {
        return error.OutOfMemory;
    };
}

/// What each enabled installed plugin but `skipping` uses of the others, each manifest read
/// in the request's scratch and only what a user holds kept: a loop over every plugin takes
/// one manifest's memory, and no plugin's row (up to three manifests) is read whole.
fn installed_users(ctx: *Ctx, skipping: []const u8) Error![]const fit.User {
    std.debug.assert(ctx.now_ms >= 0);
    std.debug.assert(skipping.len > 0);

    var users: std.ArrayList(fit.User) = .empty;

    for (try store.sandboxed_plugins.needs(ctx.db, ctx.arena)) |plugin| {
        if (plugin.enabled and !std.mem.eql(u8, plugin.name, skipping)) {
            users.append(ctx.arena, try user_kept(ctx, plugin.name)) catch {
                return error.OutOfMemory;
            };
        }
    }

    return users.items;
}

/// One installed plugin's user side, worked out in the scratch and copied to be kept.
fn user_kept(ctx: *Ctx, name: []const u8) Error!fit.User {
    std.debug.assert(name.len > 0);

    const scratch = try ctx.scratch();
    const begun = scratch.mark();
    defer scratch.rewind(begun);

    // Inside a loop already working in the scratch, what is kept would go with the rewind.
    const working = if (scratch.holds(ctx.arena)) ctx.arena else scratch.allocator();
    const text = try store.sandboxed_plugins.provided_of(ctx.db, working, name) orelse {
        return error.NotFound;
    };
    const manifest = try state.parse_provided(working, text);

    return model.deep_copy.copy(fit.User, ctx.arena, user_of(&manifest)) catch {
        return error.OutOfMemory;
    };
}

const contract = model.contract;

const Reserve = struct {
    sku: []const u8,
    quantity: u32,
};

fn test_manifest(
    comptime Sends: type,
    depends: []const []const u8,
    works: []const []const u8,
) Manifest {
    std.debug.assert(depends.len + works.len > 0);

    return .{
        .format = model.sandboxed_plugin.format,
        .name = "cart",
        .version = "0.1.0",
        .summary = "Uses inventory",
        .depends_on = depends,
        .compatible_with = works,
        .remotes = &.{.{
            .name = "inventory.reserve",
            .input = comptime contract.describe(Sends),
            .output = comptime contract.describe(struct {
                held: bool,
            }),
        }},
    };
}

test "contracts: a required misfit refuses, an optional one does not" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var ctx = harness.ctx(.system);
    const there = [_]fit.Provider{.{
        .plugin = "inventory",
        .version = "1.4.0",
        .operations = &.{.{
            .name = "inventory.reserve",
            .input = comptime contract.describe(Reserve),
            .output = comptime contract.describe(struct {
                held: bool,
                left: u32,
            }),
        }},
    }};

    const fits = test_manifest(Reserve, &.{"inventory@^1"}, &.{});
    try check_user(&ctx, &fits, &there);

    const required = test_manifest(struct {
        sku: []const u8,
    }, &.{"inventory@^1"}, &.{});
    try std.testing.expectError(error.Failed, check_user(&ctx, &required, &there));

    const optional = test_manifest(struct {
        sku: []const u8,
    }, &.{}, &.{"inventory"});
    try check_user(&ctx, &optional, &there);

    const too_new = test_manifest(Reserve, &.{"inventory@^2"}, &.{});
    try std.testing.expectError(error.Failed, check_user(&ctx, &too_new, &there));
}
