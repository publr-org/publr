//! The scripts plugins may put on the site's pages (`.site_scripts`) and the administrator's
//! approval of each: kept in a setting per script holding the fingerprint it was approved
//! with (`model/site_script.zig`), so a script whose address or file changed since reads as
//! not approved.
const std = @import("std");
const sdk = @import("../sdk.zig");
const store = @import("../store.zig");
const model = @import("../model/site_script.zig");
const registry = @import("../server/registry.zig");
const deps = @import("../lib/deps.zig");

pub const SiteScript = model.SiteScript;
pub const Value = model.Value;

/// What a built page writing site output depends on for the approvals: raised by every
/// approve and revoke.
pub const dependency_key = "site_scripts";

/// The key a built page records for each script it carries: `site_script:<plugin>.<name>`,
/// so the pages a script is on are listed from the dependency index.
pub fn page_key(
    arena: std.mem.Allocator,
    plugin: []const u8,
    name: []const u8,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(name.len > 0);

    return std.mem.concat(arena, u8, &.{ "site_script:", plugin, ".", name });
}

/// The scripts `plugin` declares, compiled in or installed; none for a plugin not here.
pub fn declared_of(ctx: *const sdk.Ctx, plugin: []const u8) []const SiteScript {
    std.debug.assert(plugin.len > 0);

    for (registry.site_scripts) |one| {
        if (std.mem.eql(u8, one.plugin, plugin)) {
            return one.scripts;
        }
    }

    const sandboxed = ctx.sandboxed_plugins orelse return &.{};

    for (sandboxed.manifests()) |manifest| {
        if (std.mem.eql(u8, manifest.name, plugin)) {
            return manifest.site_scripts;
        }
    }

    return &.{};
}

/// `plugin`'s script `name`, declared and well made; null when there is no such script.
pub fn find(ctx: *const sdk.Ctx, plugin: []const u8, name: []const u8) ?SiteScript {
    std.debug.assert(plugin.len > 0);

    for (declared_of(ctx, plugin)) |script| {
        if (std.mem.eql(u8, script.name, name) and model.problem(script) == null) {
            return script;
        }
    }

    return null;
}

fn setting_key(arena: std.mem.Allocator, plugin: []const u8, name: []const u8) ![]const u8 {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(name.len > 0);

    return std.mem.concat(arena, u8, &.{ "site_script.", plugin, ".", name });
}

/// Whether `script` of `plugin` was approved as it is now.
pub fn is_approved(ctx: *sdk.Ctx, plugin: []const u8, script: SiteScript) sdk.Error!bool {
    std.debug.assert(model.problem(script) == null);

    const key = try setting_key(ctx.arena, plugin, script.name);
    const kept = try store.settings.get(ctx.db, ctx.arena, key) orelse return false;
    const now = model.fingerprint(script);

    return std.mem.eql(u8, kept, &now);
}

/// A script that may be written on a page, with the settings filled in for it.
pub const Placeable = struct {
    script: SiteScript,
    values: []const Value,
};

/// `plugin`'s script `name` if it may be written on a page: declared, well made, approved
/// as it is now, every required setting filled in; null otherwise.
pub fn approved(ctx: *sdk.Ctx, plugin: []const u8, name: []const u8) sdk.Error!?Placeable {
    std.debug.assert(plugin.len > 0);

    const script = find(ctx, plugin, name) orelse return null;

    if (!try is_approved(ctx, plugin, script)) {
        return null;
    }

    const values = try values_of(ctx, plugin, script);

    if (!model.ready(script, values)) {
        return null;
    }

    return .{
        .script = script,
        .values = values,
    };
}

/// Approves `plugin`'s script `name` as it is now; `error.NotFound` when there is none.
pub fn approve(ctx: *sdk.Ctx, plugin: []const u8, name: []const u8) sdk.Error!void {
    std.debug.assert(plugin.len > 0);

    const script = find(ctx, plugin, name) orelse return error.NotFound;
    const key = try setting_key(ctx.arena, plugin, script.name);
    const print = model.fingerprint(script);

    try store.settings.set(ctx.db, key, &print, ctx.now_ms);
    raise(ctx);
}

/// Takes back the approval of `plugin`'s script `name`; nothing when it had none.
pub fn revoke(ctx: *sdk.Ctx, plugin: []const u8, name: []const u8) sdk.Error!void {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(name.len > 0);

    if (name.len > model.name_len_max) {
        return error.Invalid;
    }

    try store.settings.delete(ctx.db, try setting_key(ctx.arena, plugin, name));
    raise(ctx);
}

fn values_key(arena: std.mem.Allocator, plugin: []const u8, name: []const u8) ![]const u8 {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(name.len > 0);

    return std.mem.concat(arena, u8, &.{ "site_script_values.", plugin, ".", name });
}

/// The settings the owner filled in for `plugin`'s `script`, declared ones only, in their
/// declared order; a setting with no value is left out.
pub fn values_of(ctx: *sdk.Ctx, plugin: []const u8, script: SiteScript) sdk.Error![]const Value {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(script.settings.len <= model.settings_max);

    if (script.settings.len == 0) {
        return &.{};
    }

    const key = try values_key(ctx.arena, plugin, script.name);
    const kept = try store.settings.get(ctx.db, ctx.arena, key) orelse return &.{};
    // JSON at the edge: the owner's script settings, stored as a settings value.
    const parsed = std.json.parseFromSliceLeaky([]const Value, ctx.arena, kept, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A value kept in another shape reads as none: the owner fills it in again.
        else => return &.{},
    };
    var shown: std.ArrayList(Value) = .empty;

    for (script.settings) |setting| {
        for (parsed) |one| {
            if (std.mem.eql(u8, one.name, setting.name) and one.value.len > 0) {
                try shown.append(ctx.arena, one);
                break;
            }
        }
    }

    return shown.items;
}

/// Keeps the owner's settings for `plugin`'s script `name`: each a declared setting and a
/// value that fits, an empty value clearing it. `error.NotFound` for no such script,
/// `error.Invalid` (with the problem) for a setting it does not declare or a value that
/// does not fit.
pub fn set_values(
    ctx: *sdk.Ctx,
    plugin: []const u8,
    name: []const u8,
    given: []const Value,
) sdk.Error!void {
    std.debug.assert(plugin.len > 0);

    const script = find(ctx, plugin, name) orelse return error.NotFound;

    if (given.len > model.settings_max) {
        return error.Invalid;
    }

    for (given) |one| {
        if (model.setting_of(script, one.name) == null) {
            return ctx.refuse(&.{.{
                .field = "values",
                .message = "Only the settings the script declares",
            }});
        }

        if (model.value_problem(one.value)) |why| {
            return ctx.refuse(&.{.{
                .field = "values",
                .message = why,
            }});
        }
    }

    const key = try values_key(ctx.arena, plugin, script.name);
    // JSON at the edge: the owner's script settings, stored as a settings value.
    const text = try sdk.stringify(ctx.arena, given);

    try store.settings.set(ctx.db, key, text, ctx.now_ms);
    raise(ctx);
}

/// Built pages that write site output are built again.
fn raise(ctx: *sdk.Ctx) void {
    std.debug.assert(dependency_key.len > 0);

    var index: deps.Index = .{
        .db = ctx.db,
        .options = .{
            .quiet_ms = deps.quiet_ms,
        },
    };

    index.invalidate(&.{dependency_key}, ctx.now_ms) catch {
        ctx.dependency_failure = true;
    };
}
