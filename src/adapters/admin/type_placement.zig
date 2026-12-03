//! Where a type lives, which apps it is shared with and who reads it, on the type's
//! settings form: drawn from the definition and the project's apps, read back from the post.
const std = @import("std");
const admin = @import("../admin.zig");
const model = @import("../../model.zig");
const app_scope = @import("app_scope.zig");
const values_of = @import("type_fields/settings.zig").values_of;
const registry = @import("../../server/registry.zig");

const Error = admin.Error;
const Form = admin.Form;
const Session = admin.Session;
const Def = model.content_type.Def;
const Shared = model.content_type.Shared;
const AppItem = admin.views.TypeForm.AppsItem;
const ShareItem = admin.views.TypeForm.SharesItem;
const RoleItem = admin.views.TypeForm.RolesItem;
const AccessRoleItem = admin.views.TypeForm.Access_rolesItem;
const AccessFieldItem = admin.views.TypeForm.Access_fieldsItem;

pub const Props = struct {
    has_apps: bool,
    is_global: bool,
    home: []const u8,
    apps: []const AppItem,
    share_all: bool,
    shares: []const ShareItem,
    /// The site's roles, those the type keeps its staff to ticked.
    roles: []const RoleItem,
    /// Who reads its live records without a staff role: `anyone`, `signed_in`, `roles`,
    /// `none`; the roles ticked for `roles`.
    access: []const u8,
    access_roles: []const AccessRoleItem,
    /// The type's fields that can hold a person's id, the one its default names selected.
    access_fields: []const AccessFieldItem,
    /// A default the card cannot show, as people read it; empty when it can.
    access_kept: []const u8,
};

/// A new type lives in the app the admin is narrowed to, else it is Global.
pub fn new_def(session: *const Session, def: Def) Def {
    std.debug.assert(def.handle.len == 0);
    std.debug.assert(def.app.len == 0);

    var placed = def;

    placed.app = app_scope.of(session).app_name() orelse "";

    return placed;
}

pub fn props_of(session: *Session, def: Def) Error!Props {
    std.debug.assert(session.project.apps.len <= 1024);
    std.debug.assert(def.app.len <= 64);

    const arena = session.arena;
    const project_apps = session.project.apps;
    const shared = model.content_type.shared_of(def);
    const apps = try arena.alloc(AppItem, project_apps.len);
    var shares: std.ArrayList(ShareItem) = .empty;

    for (project_apps, apps) |*app, *item| {
        const name = app.spec.name;
        const home = std.mem.eql(u8, name, def.app);

        item.* = .{
            .value = name,
            .label = app.spec.label,
            .selected = home,
        };

        try shares.append(arena, .{
            .value = name,
            .label = app.spec.label,
            .checked = !home and listed(shared.apps, name),
        });
    }

    return .{
        .has_apps = project_apps.len > 0,
        .is_global = def.app.len == 0,
        .home = def.app,
        .apps = apps,
        .share_all = shared.all,
        .shares = shares.items,
        .roles = try roles_of(session, def),
        .access = access_choice(def),
        .access_roles = try access_roles_of(session, def),
        .access_fields = try access_fields_of(arena, def),
        .access_kept = if (std.mem.eql(u8, access_choice(def), "kept"))
            try std.mem.join(arena, ", ", def.access)
        else
            "",
    };
}

/// The type's default as the Access card's choices: anyone, signed in, roles, no one, the
/// person a field names, or as set in code when it names what the card cannot (a plugin's
/// rule or key, or more than one kind of who).
fn access_choice(def: Def) []const u8 {
    std.debug.assert(def.access.len <= model.access.default_max);

    if (def.public) {
        return "anyone";
    }

    var roles: u32 = 0;
    var signed_in = false;
    var field = false;

    for (def.access) |who| {
        if (std.mem.eql(u8, who, model.access.signed_in)) {
            signed_in = true;
        } else if (std.mem.startsWith(u8, who, "role:")) {
            roles += 1;
        } else if (std.mem.startsWith(u8, who, model.access.field_prefix)) {
            field = true;
        } else {
            return "kept";
        }
    }

    const kinds = @as(u32, @intFromBool(signed_in)) + @intFromBool(field) +
        @intFromBool(roles > 0);

    if (kinds > 1 or (field and def.access.len > 1)) {
        return "kept";
    }

    if (signed_in) {
        return "signed_in";
    }

    if (field) {
        return "field";
    }

    return if (roles > 0) "roles" else "none";
}

/// The type's fields that can hold a person's id (text or a reference).
fn access_fields_of(arena: std.mem.Allocator, def: Def) Error![]const AccessFieldItem {
    std.debug.assert(def.fields.len <= 1 << 16);

    const kinds = @import("../../model/kinds.zig");
    var items: std.ArrayList(AccessFieldItem) = .empty;

    for (def.fields) |field| {
        const kind = kinds.find(&kinds.core, field.kind) orelse continue;

        if (kind.storage != .text and kind.storage != .ref) {
            continue;
        }

        const key = try std.mem.concat(arena, u8, &.{ model.access.field_prefix, field.name });

        try items.append(arena, .{
            .value = field.name,
            .label = if (field.label.len > 0) field.label else field.name,
            .selected = listed(def.access, key),
        });
    }

    return items.items;
}

fn access_roles_of(session: *Session, def: Def) Error![]const AccessRoleItem {
    std.debug.assert(def.access.len <= model.access.default_max);

    const role_operations = @import("../../operations/role.zig");
    const found = registry.SDK.dispatch(&session.ctx, role_operations.List, .{}) catch {
        return &.{};
    };
    var items: std.ArrayList(AccessRoleItem) = .empty;

    for (found.roles) |each| {
        const key = try std.mem.concat(session.arena, u8, &.{ "role:", each.name });

        try items.append(session.arena, .{
            .value = each.name,
            .label = try session.declared_by(each.owner, each.label),
            .checked = listed(def.access, key),
        });
    }

    return items.items;
}

/// The Access card's choice as the type's default: `public` and the `access` list.
fn read_access(
    arena: std.mem.Allocator,
    form: *const Form,
    def: *Def,
    choice: []const u8,
) Error!void {
    std.debug.assert(form.len <= admin.form_pairs_max);
    std.debug.assert(choice.len > 0);

    // A default set in code stays as it is: the card cannot say it.
    if (std.mem.eql(u8, choice, "kept")) {
        return read_messages(form, def);
    }

    def.public = std.mem.eql(u8, choice, "anyone") or std.mem.eql(u8, choice, "public");
    def.access = &.{};

    if (std.mem.eql(u8, choice, "field")) {
        const name = form.text("access_field") orelse "";

        if (name.len > 0) {
            const key = try std.mem.concat(arena, u8, &.{ model.access.field_prefix, name });

            def.access = try arena.dupe([]const u8, &.{key});
        }
    } else if (std.mem.eql(u8, choice, "signed_in")) {
        def.access = &.{model.access.signed_in};
    } else if (std.mem.eql(u8, choice, "roles")) {
        var keys: std.ArrayList([]const u8) = .empty;

        for (try values_of(arena, form, "access_roles")) |name| {
            try keys.append(arena, try std.mem.concat(arena, u8, &.{ "role:", name }));
        }

        def.access = keys.items;
    }

    read_messages(form, def);
}

fn read_messages(form: *const Form, def: *Def) void {
    std.debug.assert(form.len <= admin.form_pairs_max);

    if (form.get("sign_in_message")) |text| {
        def.sign_in_message = text;
    }

    if (form.get("access_message")) |text| {
        def.access_message = text;
    }
}

fn roles_of(session: *Session, def: Def) Error![]const RoleItem {
    std.debug.assert(def.roles.len <= model.role.roles_max);

    const role_operations = @import("../../operations/role.zig");
    // Someone who may not list the roles sees none to tick; the type keeps its own.
    const found = registry.SDK.dispatch(&session.ctx, role_operations.List, .{}) catch {
        return &.{};
    };
    var items: std.ArrayList(RoleItem) = .empty;

    for (found.roles) |each| {
        try items.append(session.arena, .{
            .value = each.name,
            .label = try session.declared_by(each.owner, each.label),
            .checked = listed(def.roles, each.name),
        });
    }

    return items.items;
}

/// The post over `base`: the app it lives in, who it is shared with, Public or Private
/// and a Private one's roles.
/// A form without the app questions (a project with no apps) keeps where it lives.
pub fn read(arena: std.mem.Allocator, form: *const Form, base: Def) Error!Def {
    std.debug.assert(form.len <= admin.form_pairs_max);
    std.debug.assert(base.handle.len <= model.content_type.handle_len_max);

    var def = base;

    if (form.get("access")) |access| {
        try read_access(arena, form, &def, access);
        def.roles = if (def.public) &.{} else try values_of(arena, form, "roles");
    }

    const share = form.text("share") orelse return def;

    def.app = form.text("app") orelse "";

    const apps = try values_of(arena, form, "shared");
    var others: std.ArrayList([]const u8) = .empty;

    for (apps) |name| {
        if (!std.mem.eql(u8, name, def.app)) {
            try others.append(arena, name);
        }
    }

    const shared: Shared = .{
        .all = std.mem.eql(u8, share, "all"),
        .apps = others.items,
    };
    const default = model.content_type.shared_of(.{
        .handle = def.handle,
        .name = def.name,
        .app = def.app,
        .fields = &.{},
    });
    const is_default = shared.all == default.all and shared.apps.len == 0;

    def.shared = if (is_default) null else shared;

    return def;
}

fn listed(names: []const []const u8, name: []const u8) bool {
    std.debug.assert(names.len <= model.content_type.shared_apps_max);
    std.debug.assert(names.len <= model.role.roles_max);
    std.debug.assert(name.len > 0);

    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) {
            return true;
        }
    }

    return false;
}
