//! Who sees a field (`field.Visibility`): a record as read leaves out each top-level field
//! the reader may not see. The declaring plugin always sees it. A rule (`roles`,
//! `plugin_only`, a plugin's own `rule` operation) admits whom it names, and administrators
//! always (they could give themselves any role); only `plugin_only` keeps them out.
//! The system (builds, jobs) sees every field but a plugin-only one; a device or a visitor
//! only what a rule names for them. Viewing as someone (`Ctx.view_as`), the field is judged
//! as for them.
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

/// `strip` for one record: a field decided by its plugin's rule asks the rule about it. The
/// fields left out that the reader is told of (all but `unlisted` ones), for the answer's
/// `restricted`.
pub fn strip_record(
    ctx: *Ctx,
    fields: []const model.field.Def,
    record_id: []const u8,
    document: *Value,
) error{OutOfMemory}![]const []const u8 {
    std.debug.assert(fields.len <= model.field.fields_max);

    if (document.* != .object) {
        return &.{};
    }

    var told: std.ArrayList([]const u8) = .empty;

    for (fields) |field| {
        const narrowed = model.field.hidden(field.visibility);

        if (narrowed and !sees_record(ctx, field.visibility, record_id)) {
            _ = document.object.orderedRemove(field.name);

            if (!field.visibility.unlisted) {
                try told.append(ctx.arena, field.name);
            }
        }
    }

    return told.items;
}

/// Whether the caller may set `field`'s value: anyone, but a `read_only` field only its
/// type's owner (`owner`, the plugin that declared it) and the system.
pub fn writes(ctx: *const Ctx, owner: []const u8, field: model.field.Def) bool {
    std.debug.assert(field.name.len > 0);

    if (!field.read_only) {
        return true;
    }

    const plugin = switch (ctx.caller) {
        .plugin => |caller| caller.name,
        else => ctx.plugin,
    };

    if (owner.len > 0 and std.mem.eql(u8, plugin, owner)) {
        return true;
    }

    return ctx.caller == .system and ctx.view_as == null;
}

/// `writes` for the field of `fields` named `name`; a name no field has is not this check's.
pub fn writes_named(
    ctx: *const Ctx,
    owner: []const u8,
    fields: []const model.field.Def,
    name: []const u8,
) bool {
    std.debug.assert(fields.len <= model.field.fields_max);

    for (fields) |field| {
        if (std.mem.eql(u8, field.name, name)) {
            return writes(ctx, owner, field);
        }
    }

    return true;
}

/// Leaves out of `given` every field the caller may not set (`writes`): a write ignores
/// what they send for it.
pub fn drop_unwritable(
    ctx: *const Ctx,
    owner: []const u8,
    fields: []const model.field.Def,
    given: *Value,
) void {
    std.debug.assert(fields.len <= model.field.fields_max);

    if (given.* != .object) {
        return;
    }

    for (fields) |field| {
        if (!writes(ctx, owner, field)) {
            _ = given.object.orderedRemove(field.name);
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

    const held = held_roles(ctx) orelse {
        // The system reads on everyone's behalf (builds, jobs); a device or a visitor not.
        return ctx.caller == .system and ctx.view_as == null;
    };

    for (held) |name| {
        if (std.mem.eql(u8, name, role.admin)) {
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
    const Asked = struct {
        record: []const u8,
        reader: struct {
            user: []const u8,
            roles: []const []const u8,
        },
    };
    const Answer = struct {
        visible: bool = false,
    };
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

    // Asked with the struct, answered in one: no JSON, compiled in or installed.
    const answer = registry.SDK.call_named(&plugin, operation, Asked, Answer, .{
        .record = record_id,
        .reader = .{
            .user = user,
            .roles = held_roles(ctx) orelse &.{},
        },
    }) catch |err| {
        std.log.warn("visibility rule {s} did not answer: {t}", .{ operation, err });
        return false;
    };

    ctx.next_operation_id = plugin.next_operation_id;

    return answer.visible;
}

test "a rule admits whom it names and administrators; viewing as, as them" {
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

    try std.testing.expect(sees(&admin, doctors));
    try std.testing.expect(!sees(&admin, only_plugin));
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

test "a field withheld is named to the reader; an unlisted one is not" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    const fields: []const model.field.Def = &.{
        .{
            .name = "salary",
            .label = "Salary",
            .kind = "string",
            .visibility = .{
                .roles = &.{"editor"},
                .plugin = "jobs",
            },
        },
        .{
            .name = "flag",
            .label = "Flag",
            .kind = "string",
            .visibility = .{
                .roles = &.{"editor"},
                .unlisted = true,
                .plugin = "jobs",
            },
        },
    };
    var reader = harness.ctx(.{
        .user = .{
            .id = "u1",
            .roles = &.{"contributor"},
        },
    });
    var document = try std.json.parseFromSliceLeaky(Value, reader.arena,
        \\{"name":"Ann","salary":"14 000","flag":"yes"}
    , .{});
    const told = try strip_record(&reader, fields, "r1", &document);

    try std.testing.expectEqual(@as(usize, 1), told.len);
    try std.testing.expectEqualStrings("salary", told[0]);
    try std.testing.expect(document.object.get("salary") == null);
    try std.testing.expect(document.object.get("flag") == null);
    try std.testing.expect(document.object.get("name") != null);
}

test "a read-only field is set by its plugin alone; what others send is dropped" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    const fields: []const model.field.Def = &.{
        .{
            .name = "first",
            .label = "First",
            .kind = "user",
            .read_only = true,
        },
        .{
            .name = "note",
            .label = "Note",
            .kind = "string",
        },
    };
    var admin = harness.ctx(.{
        .user = .{
            .id = "u1",
            .roles = &.{role.admin},
        },
    });
    var plugin = harness.ctx(.anonymous);
    var other = harness.ctx(.anonymous);

    plugin.plugin = "chat";
    other.plugin = "spam";

    try std.testing.expect(!writes(&admin, "chat", fields[0]));
    try std.testing.expect(writes(&admin, "chat", fields[1]));
    try std.testing.expect(writes(&plugin, "chat", fields[0]));
    try std.testing.expect(!writes(&other, "chat", fields[0]));
    try std.testing.expect(!writes_named(&admin, "chat", fields, "first"));

    var given = try std.json.parseFromSliceLeaky(Value, admin.arena,
        \\{"first":"u9","note":"hi"}
    , .{});

    drop_unwritable(&admin, "chat", fields, &given);

    try std.testing.expect(given.object.get("first") == null);
    try std.testing.expect(given.object.get("note") != null);
}
