//! Who sees a field (`field.Visibility`): a record as read leaves out each top-level field
//! the reader may not see. The declaring plugin always sees it. A rule (`roles`,
//! `plugin_only`, a plugin's own `rule` operation) admits whom it names, administrators only
//! when it names their role; the old levels keep their meaning: restricted is the plugin, its
//! roles and administrators (and the system); special the plugin and its roles alone. Viewing
//! as someone (`Ctx.view_as`), the field is judged as for them.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const model = @import("../../model.zig");
const registry = @import("../../server/registry.zig");

const Ctx = sdk.Ctx;
const Value = std.json.Value;
const role = model.role;

/// Leaves out of `document` every field of `fields` the caller may not see. A field decided
/// by a plugin's rule, with no record named, is left out (`strip_record` asks the rule).
pub fn strip(ctx: *const Ctx, fields: []const model.field.Def, document: *Value) void {
    std.debug.assert(fields.len <= model.field.fields_max);

    if (document.* != .object) {
        return;
    }

    for (fields) |field| {
        if (model.field.hidden(field.visibility) and !sees(ctx, field.visibility)) {
            _ = document.object.orderedRemove(field.name);
        }
    }

    std.debug.assert(document.* == .object);
}

/// `strip` for one record: a field decided by its plugin's rule asks the rule about it.
pub fn strip_record(
    ctx: *Ctx,
    fields: []const model.field.Def,
    record_id: []const u8,
    document: *Value,
) void {
    std.debug.assert(fields.len <= model.field.fields_max);

    if (document.* != .object) {
        return;
    }

    for (fields) |field| {
        const narrowed = model.field.hidden(field.visibility);

        if (narrowed and !sees_record(ctx, field.visibility, record_id)) {
            _ = document.object.orderedRemove(field.name);
        }
    }
}

/// Whether any field of `fields` is one only some may read.
pub fn any_hidden(fields: []const model.field.Def) bool {
    std.debug.assert(fields.len <= model.field.fields_max);

    for (fields) |field| {
        if (model.field.hidden(field.visibility)) {
            return true;
        }
    }

    return false;
}

/// Whether the caller sees a field so visible, without asking a plugin's rule (one is not
/// seen here: `sees_record` asks it).
pub fn sees(ctx: *const Ctx, visibility: model.field.Visibility) bool {
    std.debug.assert(model.field.hidden(visibility));
    std.debug.assert(visibility.roles.len <= role.user_roles_max * 4);

    return seen(ctx, visibility) orelse false;
}

/// `sees`, the plugin's rule asked about the record when the field has one.
pub fn sees_record(ctx: *Ctx, visibility: model.field.Visibility, record_id: []const u8) bool {
    std.debug.assert(model.field.hidden(visibility));

    if (seen(ctx, visibility)) |decided| {
        return decided;
    }

    return asked(ctx, visibility, record_id);
}

/// Decided by the rule's parts Publr works out itself; null when only the plugin's rule can
/// say.
fn seen(ctx: *const Ctx, visibility: model.field.Visibility) ?bool {
    std.debug.assert(model.field.hidden(visibility));

    const plugin = switch (ctx.caller) {
        .plugin => |caller| caller.name,
        else => ctx.plugin,
    };

    // Viewing as someone: judged as them, never as the plugin or the system.
    if (ctx.view_as == null and plugin.len > 0 and std.mem.eql(u8, plugin, visibility.plugin)) {
        return true;
    }

    if (visibility.plugin_only) {
        return false;
    }

    const legacy = visibility.restricted or visibility.special;
    const held = held_roles(ctx);

    if (held == null) {
        // The system: the old restricted level admits it, and every new rule does (builds
        // and jobs read on everyone's behalf); special never.
        const system = ctx.caller == .system and ctx.view_as == null;

        return system and !visibility.special;
    }

    for (held.?) |name| {
        if (legacy and !visibility.special and std.mem.eql(u8, name, role.admin)) {
            return true;
        }

        for (visibility.roles) |allowed| {
            if (std.mem.eql(u8, name, allowed)) {
                return true;
            }
        }
    }

    return if (visibility.rule.len > 0) null else false;
}

/// The roles the field is judged by: the one viewed as, else the person calling; null for
/// the system, a device or a visitor.
fn held_roles(ctx: *const Ctx) ?[]const []const u8 {
    std.debug.assert(ctx.now_ms >= 0);

    if (ctx.view_as) |reader| {
        return reader.roles;
    }

    if (ctx.caller != .user) {
        return null;
    }

    return ctx.caller.roles() orelse &.{};
}

/// The plugin's own rule asked whether the reader sees the field on this record; a rule
/// that fails, or a record not named, keeps it locked.
fn asked(ctx: *Ctx, visibility: model.field.Visibility, record_id: []const u8) bool {
    std.debug.assert(visibility.rule.len > 0);

    if (record_id.len == 0 or visibility.plugin.len == 0) {
        return false;
    }

    const user = if (ctx.view_as) |reader| reader.user_id else ctx.caller.user_id() orelse "";
    const input = std.json.Stringify.valueAlloc(ctx.arena, .{
        .record = record_id,
        .reader = .{
            .user = user,
            .roles = held_roles(ctx) orelse &.{},
        },
    }, .{}) catch return false;
    const operation = std.fmt.allocPrint(ctx.arena, "{s}.{s}", .{
        visibility.plugin,
        visibility.rule,
    }) catch return false;
    var plugin = ctx.*;

    plugin.caller = .system;
    plugin.plugin = visibility.plugin;
    plugin.plugin_code = false;
    plugin.app_plugins = null;
    plugin.reads = null;
    plugin.view_as = null;

    const output = registry.SDK.call_json(&plugin, operation, input) catch |err| {
        std.log.warn("visibility rule {s} did not answer: {t}", .{ operation, err });
        return false;
    };

    ctx.next_operation_id = plugin.next_operation_id;

    const Answer = struct {
        visible: bool = false,
    };
    const answer = std.json.parseFromSliceLeaky(Answer, ctx.arena, output, .{
        .ignore_unknown_fields = true,
    }) catch return false;

    return answer.visible;
}

test "a restricted field: its plugin, its roles and administrators; a special one, not them" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    const restricted: model.field.Visibility = .{
        .restricted = true,
        .roles = &.{"pharmacist"},
        .plugin = "pharmacy",
    };
    var special = restricted;

    special.special = true;

    const admin = harness.ctx(.{
        .user = .{
            .id = "u1",
        },
    });
    const pharmacist = harness.ctx(.{
        .user = .{
            .id = "u2",
            .roles = &.{"pharmacist"},
        },
    });
    var plugin = harness.ctx(.anonymous);

    plugin.plugin = "pharmacy";

    const visitor = harness.ctx(.anonymous);
    const system = harness.ctx(.system);

    try std.testing.expect(sees(&admin, restricted));
    try std.testing.expect(!sees(&admin, special));
    try std.testing.expect(sees(&pharmacist, special));
    try std.testing.expect(sees(&plugin, special));
    try std.testing.expect(!sees(&visitor, restricted));
    try std.testing.expect(sees(&system, restricted));
    try std.testing.expect(!sees(&system, special));
}

test "a rule admits whom it names: administrators only when named; viewing as, as them" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    const doctors: model.field.Visibility = .{
        .roles = &.{"doctor"},
        .plugin = "clinic",
    };
    const only_plugin: model.field.Visibility = .{
        .plugin_only = true,
        .plugin = "clinic",
    };
    const admin = harness.ctx(.{
        .user = .{
            .id = "u1",
            .roles = &.{role.admin},
        },
    });
    const doctor = harness.ctx(.{
        .user = .{
            .id = "u2",
            .roles = &.{"doctor"},
        },
    });
    var plugin = harness.ctx(.anonymous);

    plugin.plugin = "clinic";

    try std.testing.expect(!sees(&admin, doctors));
    try std.testing.expect(sees(&doctor, doctors));
    try std.testing.expect(sees(&plugin, doctors));
    try std.testing.expect(!sees(&doctor, only_plugin));
    try std.testing.expect(sees(&plugin, only_plugin));

    // An administrator viewing as a doctor sees what a doctor sees, no more.
    var viewing = harness.ctx(.{
        .user = .{
            .id = "u1",
            .roles = &.{role.admin},
        },
    });

    viewing.view_as = .{
        .user_id = "view_as",
        .roles = &.{"doctor"},
    };

    try std.testing.expect(sees(&viewing, doctors));
    try std.testing.expect(!sees(&viewing, only_plugin));
}
