//! A content type's fields in the admin: the fields page (one row per field), the kind
//! picker, and the field form. Every change is the whole definition posted back through
//! `content_type update`, so existing records follow the same rules as from the CLI.
//! A field inside a group or repeater is addressed as `parent.name`, one level deep.
const std = @import("std");
const site_dimensions = @import("../../operations/dimensions.zig");
const spaces = @import("schema_space.zig");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const model = @import("../../model.zig");
const types = @import("../../operations/content_type.zig");
const type_pages = @import("types.zig");
const place_rules = @import("type_fields/place.zig");
const rules = @import("type_fields/rules.zig");
const default_value = @import("type_fields/default_value.zig");
const look = @import("type_fields/look.zig");
const type_editor = @import("type_editor.zig");
pub const columns = @import("type_fields/columns.zig");
pub const levels = @import("type_fields/levels.zig");
pub const writes = @import("type_fields/write.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const Form = admin.Form;
const Session = admin.Session;
const views = admin.views;
const Def = model.content_type.Def;
const FieldDef = model.field.Def;
const Kind = model.kinds.Kind;
const KindCard = views.KindPanel.KindsItem;
const Target = views.FieldPanel.TargetsItem;
const Taxonomy = views.FieldPanel.TaxonomiesItem;
const taxonomy_operations = @import("../../operations/taxonomy.zig");
const Level = levels.Level;
const print = type_pages.print;
const count_text = rules.count_text;
const room_text = rules.room_text;

pub const back = "/admin/types";

/// Where the field form leads: back (the picker for a new field, the parent's page for a
/// field inside a group or repeater, the type's page otherwise), to its own posts, to its
/// children.
const Links = struct {
    type_href: []const u8,
    back_href: []const u8,
    action: []const u8,
    add_child_href: []const u8,
    delete_action: ?[]const u8,
};

/// What the step back from a level is called: the picker for a new field's form, else the
/// level under it as the page's script names it, else the fields page.
fn back_label_of(session: *const Session, path: ?[]const u8) Error![]const u8 {
    std.debug.assert(path == null or path.?.len > 0);
    std.debug.assert(session.signed_in());

    if (path == null) {
        return session.translated("Kinds", .{});
    }

    const under = levels.below(session);

    return if (under.len > 0) under else session.translated("Fields", .{});
}

pub const known_of = admin.kinds_of;

/// The kind's descriptor among `known`, or the placeholder for a kind no plugin provides
/// any more.
pub fn text_of(known: []const Kind, kind: []const u8) Kind {
    std.debug.assert(kind.len <= model.kinds.string_len_max);
    std.debug.assert(known.len > 0);

    return model.kinds.lookup(known, kind);
}

/// String-like kinds take a length range.
fn has_length(known: []const Kind, kind: []const u8) bool {
    const lengthy = text_of(known, kind).has.length;

    std.debug.assert(!lengthy or model.field.is_leaf(kind));
    std.debug.assert(lengthy or !std.mem.eql(u8, kind, "string"));

    return lengthy;
}

/// Any kind may hold a list of values, except a slug (unique per type), a group, and a
/// repeater (the group that already repeats).
pub fn can_be_many(known: []const Kind, kind: []const u8) bool {
    const listable = text_of(known, kind).many_allowed;

    std.debug.assert(!listable or model.field.is_leaf(kind));
    std.debug.assert(listable or !std.mem.eql(u8, kind, "string"));

    return listable;
}

/// How lists can filter and order by fields of the kind.
pub fn family_of(known: []const Kind, kind: []const u8) model.field_filter.Family {
    std.debug.assert(kind.len > 0);

    return model.field_filter.family_of(text_of(known, kind));
}

pub fn can_search(known: []const Kind, kind: []const u8) bool {
    const searchable = text_of(known, kind).searchable_allowed;

    std.debug.assert(!searchable or text_of(known, kind).storage != .int);
    std.debug.assert(searchable or !std.mem.eql(u8, kind, "string"));

    return searchable;
}

pub fn show(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const handle = try admin.param(&session, "handle", back) orelse return;
    const got = try load(&session, handle) orelse return;

    try levels.page(&session, handle, got.definition, null);
}

/// The type, or a not-found page.
pub fn load(session: *Session, handle: []const u8) Error!?types.Get.Out {
    std.debug.assert(handle.len > 0);
    std.debug.assert(session.signed_in());

    const got = @import("schema_fields.zig").load(session, handle) catch |err| {
        try admin.fail(session, err, spaces.of(session).base());

        return null;
    };

    // The type's pages speak its owner's words for its fields and statuses.
    session.domain = got.definition.owner;

    return got;
}

/// `GET fields/new`: the kind picker, or the field form once `kind` is chosen.
pub fn new_field(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const handle = try admin.param(&session, "handle", back) orelse return;
    const got = try load(&session, handle) orelse return;
    const parent = admin.query_param(&session, "parent") orelse "";
    const chosen = admin.query_param(&session, "kind");

    if (chosen != null) {
        const kind = model.kinds.find(known_of(&session), chosen.?) orelse {
            return admin.fail(&session, error.NotFound, back);
        };
        const blank: FieldDef = .{
            .name = "",
            .label = "",
            .kind = kind.id,
        };

        return render_form(&session, handle, got.definition, blank, parent, null, &.{}, "");
    }

    try render_picker(&session, handle, got.definition, parent);
}

fn render_picker(session: *Session, handle: []const u8, def: Def, parent: []const u8) Error!void {
    std.debug.assert(handle.len > 0);
    std.debug.assert(session.signed_in());

    const arena = session.arena;
    const type_href = try spaces.hub(session, handle);
    var cards: std.ArrayList(KindCard) = .empty;

    for (known_of(session)) |text| {
        if (text.code_only) {
            continue;
        }

        if (parent.len > 0 and model.field.is_layout(text.id)) {
            continue;
        }
        if (parent.len > 0 and !model.field.is_leaf(text.id)) {
            continue;
        }

        cards.append(arena, .{
            .href = try print(arena, "{s}/fields/new?kind={s}&parent={s}", .{
                type_href,
                text.id,
                parent,
            }),
            .icon = std.meta.stringToEnum(
                @FieldType(KindCard, "icon"),
                text.icon,
            ) orelse .package,
            .label = try session.declared_named(text.id, text.label),
            .description = try session.declared_named(text.id, text.description),
        }) catch return error.OutOfMemory;
    }

    const description = if (parent.len > 0)
        try session.translated(
            "A field inside {field}",
            .{
                .values = &.{.{
                    .name = "field",
                    .value = parent,
                }},
            },
        )
    else
        try session.translated(
            "A field of {type}",
            .{
                .values = &.{.{
                    .name = "type",
                    .value = def.name,
                }},
            },
        );
    const back_href = if (parent.len > 0)
        try print(arena, "{s}/fields/{s}", .{ type_href, parent })
    else
        type_href;
    const panel = try admin.render.view(arena, views.KindPanel, .{
        .title = try session.translated("Pick a kind", .{}),
        .description = description,
        .back_href = back_href,
        .back_label = try back_label_of(session, null),
        .kinds = cards.items,
    });
    const url = if (parent.len > 0)
        try print(arena, "{s}/fields/new?parent={s}", .{ type_href, parent })
    else
        try print(arena, "{s}/fields/new", .{type_href});

    try levels.answer(session, handle, def, .{
        .url = url,
        .title = try session.translated("Pick a kind", .{}),
        .panel = panel,
    });
}

/// The field form, for a new field (`path` null) or an existing one; `problems` is what
/// the last post was refused for, if it was.
pub fn render_form(
    session: *Session,
    handle: []const u8,
    def: Def,
    field: FieldDef,
    parent: []const u8,
    path: ?[]const u8,
    problems: []const model.field.Problem,
    unseal_text: []const u8,
) Error!void {
    std.debug.assert(handle.len > 0);
    std.debug.assert(session.signed_in());

    const arena = session.arena;
    const panel = try panel_node(session, handle, def, field, parent, path, problems, unseal_text);
    const hub = try spaces.hub(session, handle);
    const url = if (path) |existing|
        try print(arena, "{s}/fields/{s}", .{ hub, existing })
    else
        try print(arena, "{s}/fields/new?kind={s}&parent={s}", .{
            hub,
            field.kind,
            parent,
        });

    try levels.answer(session, handle, def, .{
        .url = url,
        .title = if (path == null) try session.translated("New field", .{}) else field.label,
        .panel = panel,
    });
}

/// Whether Structure offers Sensitive data on the field: a top-level field holding values of
/// its own (not a reference, a layout element, the title or the slug), on a type in clear
/// whose plugin does not choose its records' vault.
pub fn sealable(known: []const Kind, def: Def, field: FieldDef, parent: []const u8) bool {
    std.debug.assert(def.fields.len <= model.field.fields_max);

    if (parent.len > 0 or field.locked or model.field.is_layout(field.kind)) {
        return false;
    }

    if (def.vault != null or def.vault_rule.len > 0 or def.kind == .media) {
        return false;
    }

    if (std.mem.eql(u8, field.name, def.title_field) or std.mem.eql(u8, field.name, "slug")) {
        return false;
    }

    const kind = model.kinds.find(known, field.kind) orelse return false;

    return kind.storage != .ref and !model.field.is_virtual(field.kind);
}

/// The field form's panel.
pub fn panel_node(
    session: *Session,
    handle: []const u8,
    def: Def,
    field: FieldDef,
    parent: []const u8,
    path: ?[]const u8,
    problems: []const model.field.Problem,
    unseal_text: []const u8,
) Error!admin.render.Node {
    std.debug.assert(handle.len > 0);
    std.debug.assert(session.signed_in());

    const arena = session.arena;
    const known = known_of(session);
    const text = text_of(known, field.kind);
    const links = try links_of(arena, try spaces.hub(session, handle), field, parent, path);
    const set = field.options;

    return admin.render.view(arena, views.FieldPanel, .{
        .csrf = session.csrf_token(),
        .title = if (path == null) try session.translated("New field", .{}) else field.label,
        .type_href = links.type_href,
        .form_id = if (parent.len > 0) "field-2" else "field-1",
        .back_href = links.back_href,
        .back_label = try back_label_of(session, path),
        .action = links.action,
        .is_new = path == null,
        .is_layout = model.field.is_layout(field.kind),
        .problems = try problem_items(arena, problems),
        .can_seal = sealable(known, def, field, parent),
        .sealed = field.encrypted,
        .lookup = field.lookup,
        .unseal = unseal_text,
        .kind = field.kind,
        .kind_label = try session.declared_named(text.id, text.label),
        .parent = parent,
        .name = field.name,
        .label = field.label,
        .label_count = try room_text(arena, field.label.len, model.field.label_len_max),
        .name_count = try room_text(arena, field.name.len, model.field.name_len_max),
        .can_be_many = can_be_many(known, field.kind),
        .many = field.many,
        .can_search = can_search(known, field.kind),
        .searchable = field.searchable,
        .can_filter = family_of(known, field.kind) != .none,
        .filterable = field.filterable,
        .can_sort = model.field_filter.sortable(family_of(known, field.kind)) and !field.many,
        .sortable = field.sortable orelse
            model.field_filter.sorts_by_default(family_of(known, field.kind)),
        .dimensions = if (model.field.is_layout(field.kind))
            &.{}
        else
            try switches_of(session, field, path == null),
        .can_title = text.title_allowed and parent.len == 0 and spaces.of(session) != .custom,
        .is_title = path != null and std.mem.eql(u8, def.title_field, field.name),
        .has_target = text.has.target,
        .targets = try targets_of(session, def, set.to),
        .has_taxonomy = text.has.taxonomy,
        .taxonomies = try taxonomies_of(session, set.taxonomy),
        .has_source = text.has.source,
        .source = set.source,
        .has_choices = text.control == .select,
        .choices = try choice_lines(arena, set.choices, set.labels),
        .on_delete = @tagName(set.reference.on_delete),
        .rules = try rules.node(session, arena, field),
        .defaults = try default_value.node(arena, known, field),
        .look = try look.node(arena, known, field),
        .conditions = try @import("field_conditions.zig").node(
            arena,
            field,
            place_rules.siblings_of(
                def,
                parent,
            ) orelse &.{},
        ),
        .is_container = !model.field.is_leaf(field.kind),
        .add_child_href = links.add_child_href,
        .children = try children_of(arena, known, links.type_href, field),
        // The field a visual type's block editor writes stays while the type is visual.
        .delete_action = if (path != null and parent.len == 0 and
            type_editor.is_edited(def, field.name))
            null
        else
            links.delete_action,
    });
}

fn links_of(
    arena: std.mem.Allocator,
    handle: []const u8,
    field: FieldDef,
    parent: []const u8,
    path: ?[]const u8,
) Error!Links {
    std.debug.assert(handle.len > 0);
    std.debug.assert(path == null or path.?.len > 0);

    const type_href = handle;
    const action = if (path) |existing|
        try print(arena, "{s}/fields/{s}/update", .{ handle, existing })
    else
        try print(arena, "{s}/fields/create", .{handle});
    const back_href = if (path == null)
        try print(arena, "{s}/fields/new?parent={s}", .{ handle, parent })
    else if (parent.len > 0)
        try print(arena, "{s}/fields/{s}", .{ type_href, parent })
    else
        type_href;
    const delete_action: ?[]const u8 = if (path) |existing|
        try print(arena, "{s}/fields/{s}/delete", .{ handle, existing })
    else
        null;

    return .{
        .type_href = type_href,
        .back_href = back_href,
        .action = action,
        .add_child_href = try print(arena, "{s}/fields/new?parent={s}", .{ type_href, field.name }),
        .delete_action = delete_action,
    };
}

fn problem_items(
    arena: std.mem.Allocator,
    problems: []const model.field.Problem,
) Error![]const views.FieldPanel.ProblemsItem {
    std.debug.assert(problems.len <= model.field.problems_max);
    std.debug.assert(back.len > 0);

    const items = try arena.alloc(views.FieldPanel.ProblemsItem, problems.len);

    for (problems, 0..) |problem, index| {
        items[index] = .{
            .path = problem.path,
            .message = problem.message,
        };
    }

    return items;
}

/// The rows of a group or repeater's own fields, for its page.
fn children_of(
    arena: std.mem.Allocator,
    known: []const Kind,
    handle: []const u8,
    field: FieldDef,
) Error![]const views.FieldPanel.ChildrenItem {
    std.debug.assert(handle.len > 0);
    std.debug.assert(field.fields.len <= model.field.fields_max);

    const rows = try arena.alloc(views.FieldPanel.ChildrenItem, field.fields.len);

    for (field.fields, 0..) |child, index| {
        const row = try columns.row_of(arena, known, handle, child, field.name, false);

        rows[index] = .{
            .path = row.path,
            .label = row.label,
            .required = row.required,
            .icon = std.meta.stringToEnum(
                @FieldType(views.FieldPanel.ChildrenItem, "icon"),
                @tagName(row.icon),
            ) orelse unreachable,
            .summary = row.summary,
            .locked = row.locked,
            .edit_href = row.edit_href,
            .move_action = row.move_action,
            .delete_action = row.delete_action,
        };
    }

    return rows;
}

/// The record types a reference of `def` may point at, the chosen ones ticked: the types
/// its app reaches (its own, Global ones, other apps' shared with it), or for a Global type
/// the Global ones. One chosen before and out of reach since stays, marked.
fn targets_of(session: *Session, def: Def, chosen: []const []const u8) Error![]const Target {
    std.debug.assert(session.signed_in());
    std.debug.assert(chosen.len <= model.field.targets_max);

    var everything = session.ctx;

    everything.app_reach = "";
    everything.app_plugins = null;

    const listed = registry.SDK.dispatch(&everything, types.List, .{
        .limit = @import("../../sdk/operation.zig").page_limit_max,
    }) catch {
        return error.OutOfMemory;
    };
    var targets: std.ArrayList(Target) = .empty;

    for (listed.types) |summary| {
        const hidden = model.design.is_design(summary.handle);
        const selected = contains(chosen, summary.handle);

        if (summary.kind != .record or hidden) {
            continue;
        }

        const reached = try target_reached(session, def, summary.handle);

        if (!reached and !selected) {
            continue;
        }

        targets.append(session.arena, .{
            .value = summary.handle,
            .label = try target_label(session, def, summary, reached),
            .selected = selected,
        }) catch return error.OutOfMemory;
    }

    // One chosen past the first types listed: offered too, so saving the field keeps it.
    for (chosen) |handle| {
        if (offered(targets.items, handle)) {
            continue;
        }

        const got = registry.SDK.dispatch(&everything, types.Get, .{
            .type = handle,
        }) catch continue;

        targets.append(session.arena, .{
            .value = handle,
            .label = got.definition.name,
            .selected = true,
        }) catch return error.OutOfMemory;
    }

    return targets.items;
}

fn offered(targets: []const Target, handle: []const u8) bool {
    std.debug.assert(handle.len > 0);

    for (targets) |target| {
        if (std.mem.eql(u8, target.value, handle)) {
            return true;
        }
    }

    return false;
}

fn target_reached(session: *Session, def: Def, handle: []const u8) Error!bool {
    std.debug.assert(handle.len > 0);
    std.debug.assert(session.signed_in());

    var everything = session.ctx;

    everything.app_reach = "";
    everything.app_plugins = null;

    const got = registry.SDK.dispatch(&everything, types.Get, .{
        .type = handle,
    }) catch return false;
    const target = got.definition;

    if (def.app.len == 0) {
        return target.app.len == 0;
    }

    return model.content_type.reached_by(target, def.app);
}

/// The type's name, after the app it lives in when that is another app, or saying it is
/// out of reach now.
fn target_label(
    session: *Session,
    def: Def,
    summary: types.Summary,
    reached: bool,
) Error![]const u8 {
    std.debug.assert(summary.handle.len > 0);
    std.debug.assert(def.app.len <= 64);

    const arena = session.arena;
    const own = std.mem.eql(u8, summary.app, def.app);

    if (!reached) {
        const app = if (def.app.len == 0)
            try session.translated("Global types", .{})
        else
            app_label(session, def.app);

        return session.translated(
            "{type} (not shared with {app})",
            .{
                .values = &.{
                    .{
                        .name = "type",
                        .value = summary.name,
                    },
                    .{
                        .name = "app",
                        .value = app,
                    },
                },
            },
        );
    }

    if (own or summary.app.len == 0) {
        return summary.name;
    }

    return std.fmt.allocPrint(arena, "{s} \u{203A} {s}", .{
        app_label(session, summary.app),
        summary.name,
    }) catch error.OutOfMemory;
}

fn app_label(session: *const Session, name: []const u8) []const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(session.project.apps.len <= 1024);

    const app = session.project.find(name) orelse return name;

    return app.spec.label;
}

/// The taxonomies a terms field may assign from, the chosen one selected.
fn taxonomies_of(session: *Session, chosen: []const u8) Error![]const Taxonomy {
    std.debug.assert(session.signed_in());
    std.debug.assert(chosen.len <= model.field.name_len_max);

    const listed = registry.SDK.dispatch(&session.ctx, taxonomy_operations.List, .{}) catch {
        return error.OutOfMemory;
    };
    var targets: std.ArrayList(Taxonomy) = .empty;

    for (listed.taxonomies) |summary| {
        targets.append(session.arena, .{
            .value = summary.handle,
            .label = summary.name,
            .selected = std.mem.eql(u8, chosen, summary.handle),
        }) catch return error.OutOfMemory;
    }

    return targets.items;
}

fn contains(list: []const []const u8, item: []const u8) bool {
    std.debug.assert(list.len <= model.field.targets_max);
    std.debug.assert(item.len > 0);

    for (list) |candidate| {
        if (std.mem.eql(u8, candidate, item)) {
            return true;
        }
    }

    return false;
}

/// A select's choices one per line, as `value | Label` where a label differs.
fn choice_lines(
    arena: std.mem.Allocator,
    choices: []const []const u8,
    labels: []const []const u8,
) Error![]const u8 {
    std.debug.assert(choices.len <= model.field.choices_max);
    std.debug.assert(labels.len == 0 or labels.len == choices.len);

    if (labels.len != choices.len) {
        return rules.join_lines(arena, choices);
    }

    const lines = try arena.alloc([]const u8, choices.len);

    for (choices, 0..) |choice, index| {
        lines[index] = if (std.mem.eql(u8, choice, labels[index]))
            choice
        else
            try print(arena, "{s} | {s}", .{ choice, labels[index] });
    }

    return rules.join_lines(arena, lines);
}

pub fn edit(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const handle = try admin.param(&session, "handle", back) orelse return;
    const path = try admin.param(&session, "name", back) orelse return;
    const got = try load(&session, handle) orelse return;
    const place = place_rules.locate(got.definition, path) orelse {
        return admin.fail(&session, error.NotFound, back);
    };

    try render_form(&session, handle, got.definition, place.field, place.parent, path, &.{}, "");
}

test {
    std.testing.refAllDecls(@This());
}

/// A choice per dimension with more than one value, in its own words: how the field holds
/// values per it. A new field starts holding the dimension with pages of its own falling back
/// when it holds words, and one value for all of the others.
fn switches_of(
    session: *Session,
    field: model.field.Def,
    is_new: bool,
) Error![]const views.FieldPanel.DimensionsItem {
    std.debug.assert(session.signed_in());
    std.debug.assert(field.kind.len > 0);

    const Choice = @typeInfo(@FieldType(views.FieldPanel.DimensionsItem, "choices")).pointer.child;
    var out: std.ArrayList(views.FieldPanel.DimensionsItem) = .empty;

    for (site_dimensions.all(&session.ctx)) |dimension| {
        // A family (each A/B test its own) is offered before it has a member.
        if (!dimension.each) {
            const values = site_dimensions.values_of(&session.ctx, dimension) catch continue;

            if (values.len < 2) {
                continue;
            }
        }

        const holds: model.dimension.Holds = if (!is_new)
            model.dimension.holds_of(field, dimension.name)
        else if (dimension.addresses and translated_by_default(field.kind))
            .fallback
        else
            dimension.default;
        const chosen = model.dimension.choice_holding(dimension.field, holds);
        const value = if (chosen) |choice| choice.value else "";
        const choices = try session.arena.alloc(Choice, dimension.field.choices.len);

        for (dimension.field.choices, choices) |choice, *shown| {
            shown.* = .{
                .value = choice.value,
                .title = try session.declared_by(dimension.plugin, choice.title),
                .description = try session.declared_by(dimension.plugin, choice.description),
            };
        }

        try out.append(session.arena, .{
            .name = dimension.name,
            .label = try session.declared_by(dimension.plugin, dimension.field.label),
            .help = try session.declared_by(dimension.plugin, dimension.field.help),
            .value = value,
            .src = if (dimension.field.drawn)
                try print(session.arena, "/admin/plugin/{s}/dimensions/{s}/frame?value={s}", .{
                    dimension.plugin,
                    dimension.name,
                    try admin.query_value(session.arena, value),
                })
            else
                "",
            .choices = choices,
        });
    }

    return out.items;
}

/// What a new field starts with: the words people read are translated, the facts shared.
pub fn translated_by_default(kind: []const u8) bool {
    std.debug.assert(kind.len > 0);

    const worded = [_][]const u8{
        "string", "text",  "richtext", "slug",
        "link",   "embed", "markdown",
    };

    for (worded) |candidate| {
        if (std.mem.eql(u8, candidate, kind)) {
            return true;
        }
    }

    return false;
}
