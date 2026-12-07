//! A content type as data: its definition (handle, names, fields), how it is checked, and
//! how it is written to and read from JSON. No database.

const std = @import("std");
const ids = @import("../lib/id.zig");
pub const field = @import("field.zig");
const kinds = @import("kinds.zig");
pub const flow = @import("flow.zig");

pub const handle_len_max: u32 = 128;
pub const name_len_max: u32 = 50;
pub const description_len_max: u32 = 500;
pub const url_len_max: u32 = 128;
pub const definition_bytes_max: u32 = 1 << 20;
pub const id_len = ids.len;
pub const statuses_max: u32 = 64;
/// The apps a type may be shared with by name, besides every app at once.
pub const shared_apps_max: u32 = 64;
/// The owner of the types core declares itself (media, templates, the moodboard): the
/// project's own, in every app's reach, as a type without an owner is.
pub const core_owner = "publr";

const public = @import("../publr/model/content_type.zig");

pub const Kind = public.Kind;
pub const Shared = public.Shared;
pub const Menu = public.Menu;
pub const View = public.View;
pub const Classified = public.Classified;
pub const NounForms = public.NounForms;
pub const NounForm = public.NounForm;
pub const Def = public.Def;

/// A type's taxonomies after an edit: the locked ones as `kept` holds them, then the rest
/// as `given` says (an administrator's ticks and the registrations taken off).
pub fn with_locked(
    arena: std.mem.Allocator,
    kept: []const Classified,
    given: []const Classified,
) error{OutOfMemory}![]const Classified {
    std.debug.assert(kept.len <= taxonomies_max);

    var list: std.ArrayList(Classified) = .empty;

    for (kept) |classified| {
        if (classified.locked) {
            try list.append(arena, classified);
        }
    }

    const locked = list.items.len;

    for (given) |classified| {
        const declared = for (list.items[0..locked]) |held| {
            if (std.mem.eql(u8, held.taxonomy, classified.taxonomy)) {
                break true;
            }
        } else false;

        if (!classified.locked and !declared) {
            try list.append(arena, classified);
        }
    }

    return list.items;
}

test "an edit keeps the declared taxonomies and takes the rest as given" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const kept = [_]Classified{
        .{
            .taxonomy = "blog.topic",
            .locked = true,
        },
        .{
            .taxonomy = "tags",
        },
    };
    const given = [_]Classified{
        .{
            .taxonomy = "blog.topic",
        },
        .{
            .taxonomy = "regions",
        },
        .{
            .taxonomy = "shipping.region",
            .removed = true,
        },
        .{
            .taxonomy = "sneaky",
            .locked = true,
        },
    };
    const got = try with_locked(arena_state.allocator(), &kept, &given);

    try std.testing.expectEqual(@as(usize, 3), got.len);
    try std.testing.expect(got[0].locked);
    try std.testing.expectEqualStrings("regions", got[1].taxonomy);
    try std.testing.expect(got[2].removed);
}

/// How many taxonomies one type's list holds.
pub const taxonomies_max: u32 = 64;

pub const menu_parents_max: u32 = 8;
pub const view_columns_max: u32 = @import("view.zig").columns_max;

/// A type's handle: a name, `[a-z][a-z0-9_]*`, or a plugin's type under the plugin's name
/// (`products.variant`).
pub fn valid_handle(handle: []const u8) bool {
    std.debug.assert(handle_len_max > 0);

    if (handle.len == 0 or handle.len > handle_len_max) {
        return false;
    }

    const dot = std.mem.indexOfScalar(u8, handle, '.') orelse return field.valid_name(handle);

    return field.valid_name(handle[0..dot]) and field.valid_name(handle[dot + 1 ..]);
}

/// What a type's own statuses are named under: the plugin that declares it
/// (`products.variant` -> `products`), else the type itself.
pub fn namespace_of(handle: []const u8) []const u8 {
    std.debug.assert(handle.len > 0);

    const dot = std.mem.indexOfScalar(u8, handle, '.') orelse return handle;

    std.debug.assert(dot > 0);

    return handle[0..dot];
}

test "a handle is a name, or a plugin's name and the type's" {
    try std.testing.expect(valid_handle("post"));
    try std.testing.expect(valid_handle("products.variant"));
    try std.testing.expect(!valid_handle("products."));
    try std.testing.expect(!valid_handle("a.b.c"));
    try std.testing.expect(!valid_handle("Post"));
    try std.testing.expectEqualStrings("products", namespace_of("products.variant"));
    try std.testing.expectEqualStrings("post", namespace_of("post"));
}

pub fn validate_def(known: []const kinds.Kind, def: Def, problems: *field.Problems) void {
    std.debug.assert(problems.len <= field.problems_max);
    std.debug.assert(handle_len_max > 0);

    if (!@import("field_group.zig").valid(def.group)) {
        problems.add("group", "invalid field group location rules");
    }

    if (def.fields.len > field.fields_max) {
        problems.add("fields", field.too_many_fields);
        return;
    }

    if (def.title_field.len > field.name_len_max) {
        problems.add("title_field", "title_field must be up to 64 characters");
        return;
    }

    if (!valid_handle(def.handle)) {
        problems.add("handle", "handle must be [a-z][a-z0-9_]*, a plugin's under its name " ++
            "(`products.variant`), up to 64 characters");
    }

    if (def.name.len == 0 or def.name.len > name_len_max) {
        problems.add("name", "name must be 1 to 50 characters");
    }

    if (def.description.len > description_len_max) {
        problems.add("description", "description must be up to 500 characters");
    }

    @import("editor.zig").validate(def.editor, def.editor_config, def.fields, problems);

    if (def.statuses.len > statuses_max) {
        problems.add("statuses", "too many statuses");
    }

    validate_flow(def, problems);

    if (!valid_url(def.url)) {
        problems.add("url", "url must be path segments of [a-z0-9_-], up to 128 characters");
    }

    validate_placement(def, problems);
    validate_taxonomies(def, problems);

    if (def.url.len > 0 and def.kind != .record) {
        problems.add("url", "only a record type can be accessible via URL");
    }

    validate_families(def, problems);
    validate_sealed(known, def, problems);

    if (def.url.len > 0 and !has_slug(def.fields)) {
        problems.add("url", "a type accessible via URL needs a slug field: each record's " ++
            "page is its address followed by the slug");
    }

    field.validate_defs(known, def.fields, 0, problems);

    if (title_field_of(def)) |title| {
        if (!kinds.lookup(known, title.kind).title_allowed) {
            problems.add("title_field", "title_field must be a field whose kind allows titles");
        }
    }
}

/// A type's taxonomies by their handles, each once.
fn validate_taxonomies(def: Def, problems: *field.Problems) void {
    std.debug.assert(problems.len <= field.problems_max);
    std.debug.assert(taxonomies_max > 0);

    if (def.taxonomies.len > taxonomies_max) {
        problems.add("taxonomies", "at most 64 taxonomies");
        return;
    }

    for (def.taxonomies, 0..) |classified, index| {
        if (!valid_handle(classified.taxonomy)) {
            problems.add("taxonomies", "taxonomies by their handles");
            return;
        }

        for (def.taxonomies[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.taxonomy, classified.taxonomy)) {
                problems.add("taxonomies", "a taxonomy is listed twice");
                return;
            }
        }
    }
}

/// A type's default access: who besides anyone (that is `public`), each named once.
fn validate_access(def: Def, problems: *field.Problems) void {
    std.debug.assert(problems.len <= field.problems_max);

    const access = @import("access.zig");

    if (def.access.len > access.default_max) {
        problems.add("access", "at most 64 entries");
        return;
    }

    for (def.access, 0..) |who, index| {
        if (!access.valid_default(who)) {
            problems.add("access", "signed_in, role:<name>, person:<user id>, field:<name>, " ++
                "rule:<plugin>.<rule> or <plugin>:<key>; anyone is public");
            return;
        }

        if (std.mem.startsWith(u8, who, access.field_prefix)) {
            if (!names_person(def, who[access.field_prefix.len..])) {
                problems.add("access", "field:<name> names a field of the type holding a " ++
                    "person's id: text or a reference");
                return;
            }
        }

        for (def.access[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier, who)) {
                problems.add("access", "an entry is named twice");
                return;
            }
        }
    }

    std.debug.assert(def.access.len <= access.default_max);
}

/// Whether the type has a field `name` whose value can be a person's id: a core kind kept
/// as text or a reference, or a plugin's kind (core can't tell, the read decides).
fn names_person(def: Def, name: []const u8) bool {
    std.debug.assert(name.len > 0);
    std.debug.assert(def.fields.len <= 1 << 16);

    for (def.fields) |each| {
        if (!std.mem.eql(u8, each.name, name)) {
            continue;
        }

        const kind = kinds.find(&kinds.core, each.kind) orelse return true;

        return kind.storage == .text or kind.storage == .ref;
    }

    return false;
}

fn validate_placement(def: Def, problems: *field.Problems) void {
    std.debug.assert(problems.len <= field.problems_max);
    std.debug.assert(shared_apps_max > 0);

    const app_name = @import("app.zig").valid_name;

    if (def.app.len > 0 and !app_name(def.app)) {
        problems.add("app", "app must be an app's name, [a-z][a-z0-9_]*");
    }

    const role_model = @import("role.zig");

    if (def.roles.len > role_model.roles_max) {
        problems.add("roles", "at most 64 roles");
    } else for (def.roles) |name| {
        if (!role_model.valid_name(name)) {
            problems.add("roles", "roles by their names, [a-z][a-z0-9_]*");
            break;
        }
    }

    validate_access(def, problems);

    const shared = def.shared orelse return;

    if (shared.apps.len > shared_apps_max) {
        problems.add("shared", "shared with at most 64 apps by name");
        return;
    }

    for (shared.apps, 0..) |name, index| {
        if (!app_name(name)) {
            problems.add("shared", "shared with apps by their names, [a-z][a-z0-9_]*");
            return;
        }

        for (shared.apps[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier, name)) {
                problems.add("shared", "an app is named twice");
                return;
            }
        }
    }
}

/// Who the type is shared with: what it says, else every app for a Global type and none
/// for an app's.
pub fn shared_of(def: Def) Shared {
    std.debug.assert(def.app.len <= 64);

    if (def.shared) |shared| {
        return shared;
    }

    return .{
        .all = def.app.len == 0,
    };
}

/// Whether the app named reaches a type living in `home` and shared as `shared`: its own
/// app always, another when shared with it.
pub fn reaches(home: []const u8, shared: Shared, app: []const u8) bool {
    std.debug.assert(app.len > 0);
    std.debug.assert(shared.apps.len <= shared_apps_max);

    if (std.mem.eql(u8, home, app) or shared.all) {
        return true;
    }

    for (shared.apps) |listed| {
        if (std.mem.eql(u8, listed, app)) {
            return true;
        }
    }

    return false;
}

pub fn reached_by(def: Def, app: []const u8) bool {
    std.debug.assert(app.len > 0);

    return reaches(def.app, shared_of(def), app);
}

pub fn has_slug(fields: []const field.Def) bool {
    std.debug.assert(fields.len <= field.fields_max);

    for (fields) |candidate| {
        if (field.is_slug(candidate.kind)) {
            return true;
        }
    }

    std.debug.assert(fields.len <= field.fields_max);

    return false;
}

fn has_title(fields: []const field.Def) bool {
    std.debug.assert(fields.len <= field.fields_max);

    for (fields) |candidate| {
        if (std.mem.eql(u8, candidate.name, "title")) {
            return std.mem.eql(u8, candidate.kind, "string");
        }
    }

    return false;
}

/// Empty, or path segments of lowercase letters, digits, `_` and `-`, joined by `/`.
pub fn valid_url(url: []const u8) bool {
    std.debug.assert(url_len_max > 0);

    if (url.len > url_len_max) {
        return false;
    }

    var previous: u8 = '/';

    for (url) |char| {
        const lower = char >= 'a' and char <= 'z';
        const digit = char >= '0' and char <= '9';
        const mark = char == '_' or char == '-';

        if (char == '/' and previous == '/') {
            return false;
        }

        if (!(lower or digit or mark or char == '/')) {
            return false;
        }

        previous = char;
    }

    std.debug.assert(url.len <= url_len_max);

    return url.len == 0 or (url[0] != '/' and url[url.len - 1] != '/');
}

/// The field records take their title from: the top-level field `title_field` names,
/// when the type has one. A type built up field by field has none until it does.
pub fn title_field_of(def: Def) ?*const field.Def {
    std.debug.assert(def.fields.len <= field.fields_max);
    std.debug.assert(def.title_field.len <= field.name_len_max or def.fields.len == 0);

    if (def.title_field.len == 0) {
        return null;
    }

    return find_field(def.fields, def.title_field);
}

pub fn find_field(fields: []const field.Def, name: []const u8) ?*const field.Def {
    std.debug.assert(fields.len <= field.fields_max);

    for (fields) |*candidate| {
        if (std.mem.eql(u8, candidate.name, name)) {
            return candidate;
        }
    }

    return null;
}

/// Everything here fails like the database does, plus `Invalid` for a definition that is
/// not the JSON we expect.
pub const Error = error{ Invalid, OutOfMemory };

fn validate_families(def: Def, problems: *field.Problems) void {
    std.debug.assert(field.options.media_types_max > 0);

    if (def.families.len > 0 and def.kind != .media) {
        problems.add("families", "only a media type takes file families");
        return;
    }

    if (def.kind == .media and !has_title(def.fields)) {
        problems.add("fields", "a media type has a `title` field: a file is titled after " ++
            "its name");
    }

    if (def.families.len > field.options.media_types_max) {
        problems.add("families", "too many file families");
        return;
    }

    for (def.families) |family| {
        if (!field.options.valid_media_type(family)) {
            problems.add("families", "families must name the library's file families");
            return;
        }
    }
}

pub fn encode(arena: std.mem.Allocator, def: Def) Error![]const u8 {
    std.debug.assert(def.handle.len > 0);
    std.debug.assert(def.fields.len <= field.fields_max);

    return std.json.Stringify.valueAlloc(arena, def, .{}) catch error.OutOfMemory;
}

/// `def` with the fields a preset kind brings (a `link`'s `url` and `label`) filled in.
pub fn with_presets(arena: std.mem.Allocator, def: Def) error{OutOfMemory}!Def {
    var given = def;

    given.fields = try @import("field/presets.zig").apply(arena, def.fields);

    std.debug.assert(given.fields.len == def.fields.len);

    return given;
}

pub fn decode(arena: std.mem.Allocator, text: []const u8) Error!Def {
    std.debug.assert(definition_bytes_max > field.name_len_max);

    if (text.len == 0 or text.len > definition_bytes_max) {
        return error.Invalid;
    }

    const options: std.json.ParseOptions = .{
        .allocate = .alloc_always,
    };

    var def = @import("../lib/json.zig").parse(Def, arena, text, options) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
    };
    def.fields = try @import("field/presets.zig").apply(arena, def.fields);
    return def;
}

/// A definition as `encode` writes it (`content_type.get` answers it so), read back whole:
/// its presets already applied, its size whatever the type grew to.
pub fn read(arena: std.mem.Allocator, text: []const u8) Error!Def {
    std.debug.assert(text.len > 0);

    const options: std.json.ParseOptions = .{
        .allocate = .alloc_always,
    };

    return @import("../lib/json.zig").parse(Def, arena, text, options) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
    };
}

/// A type's id is derived from its handle, so the same declared type gets the same id
/// in every database (copies of a project, parity harnesses); a renamed type keeps its id.
pub const id_of = ids.derived;

pub const test_post: Def = .{
    .handle = "post",
    .name = "Post",
    .public = true,
    .fields = &.{
        .{
            .name = "title",
            .label = "Title",
            .kind = "string",
            .validation = .{
                .required = true,
            },
        },
        .{
            .name = "slug",
            .label = "Slug",
            .kind = "slug",
            .options = .{
                .source = "title",
            },
        },
        .{
            .name = "body",
            .label = "Body",
            .kind = "richtext",
            .searchable = true,
        },
        .{
            .name = "views",
            .label = "Views",
            .kind = "integer",
        },
        .{
            .name = "tags",
            .label = "Tags",
            .kind = "reference",
            .many = true,
            .options = .{
                .to = &.{"tag"},
            },
        },
    },
};

/// A type's own statuses are named under it and every transition and its start name a status the
/// type has: what makes the flow one Publr can follow.
fn validate_flow(def: Def, problems: *field.Problems) void {
    std.debug.assert(def.handle.len > 0);
    std.debug.assert(def.flow.transitions.len <= flow.transitions_max);

    if (def.flow.statuses.len > statuses_max) {
        problems.add("flow", "too many statuses");
    }

    const namespace = namespace_of(def.handle);

    for (def.flow.statuses) |own| {
        const named = own.id.len > namespace.len + 1 and
            std.mem.startsWith(u8, own.id, namespace) and own.id[namespace.len] == '.';

        if (!named or own.label.len == 0) {
            problems.add("flow", "a type's own status is named under its plugin " ++
                "(`guestbook.in_review`), or its type when no plugin declares it, and labelled");
        }
    }

    if (def.flow.start.len > 0 and flow.find(def.flow, def.flow.start) == null) {
        problems.add("flow", "it starts in a status it does not have");
    }

    for (def.flow.transitions) |transition| {
        const target = flow.find(def.flow, transition.to) != null;
        var known = transition.name.len > 0 and transition.from.len > 0 and target;

        for (transition.from) |leaving| {
            known = known and flow.find(def.flow, leaving) != null;
        }

        if (!known) {
            problems.add("flow", "a transition is named and goes between statuses the type has");
        }
    }
}

test "definition validation" {
    var problems: field.Problems = .{};
    validate_def(&kinds.core, test_post, &problems);
    try std.testing.expect(problems.is_empty());

    var bad: field.Problems = .{};
    const wrong: Def = .{
        .handle = "Post",
        .name = "",
        .description = &@as([501]u8, @splat('x')),
        .title_field = "body",
        .fields = &.{.{
            .name = "body",
            .label = "Body",
            .kind = "text",
        }},
    };
    validate_def(&kinds.core, wrong, &bad);
    try std.testing.expectEqual(@as(u32, 4), bad.len);
}

test "an email field may title a record, a long text field may not" {
    var problems: field.Problems = .{};
    const signup: Def = .{
        .handle = "signup",
        .name = "Signup",
        .title_field = "email",
        .fields = &.{.{
            .validation = .{
                .unique = true,
            },
            .name = "email",
            .label = "Email",
            .kind = "email",
        }},
    };
    validate_def(&kinds.core, signup, &problems);
    try std.testing.expect(problems.is_empty());

    var refused: field.Problems = .{};
    var untitled = signup;
    untitled.title_field = "note";
    untitled.fields = &.{.{
        .name = "note",
        .label = "Note",
        .kind = "text",
    }};
    validate_def(&kinds.core, untitled, &refused);
    try std.testing.expectEqual(@as(u32, 1), refused.len);
    try std.testing.expectEqualStrings("title_field", refused.items[0].path);
}

test "a type may start empty, and its title field is whichever field the name finds" {
    var problems: field.Problems = .{};
    const empty: Def = .{
        .handle = "homepage",
        .name = "Homepage",
        .fields = &.{},
    };
    validate_def(&kinds.core, empty, &problems);
    try std.testing.expect(problems.is_empty());
    try std.testing.expect(title_field_of(empty) == null);
    try std.testing.expectEqual(Kind.record, empty.kind);

    const titled: Def = .{
        .handle = "hotel",
        .name = "Hotel",
        .kind = .settings,
        .title_field = "name",
        .fields = &.{.{
            .name = "name",
            .label = "Name",
            .kind = "string",
        }},
    };
    try std.testing.expectEqualStrings("name", title_field_of(titled).?.name);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const encoded = try encode(arena_state.allocator(), titled);
    const decoded = try decode(arena_state.allocator(), encoded);
    try std.testing.expectEqual(Kind.settings, decoded.kind);
    try std.testing.expectEqualStrings("string", decoded.fields[0].kind);

    try std.testing.expect(valid_url(""));
    try std.testing.expect(valid_url("posts"));
    try std.testing.expect(valid_url("blog/posts"));
    try std.testing.expect(!valid_url("/posts"));
    try std.testing.expect(!valid_url("posts//x"));
    try std.testing.expect(!valid_url("Posts"));

    var url_problems: field.Problems = .{};
    var unlisted = empty;
    unlisted.url = "pages";
    validate_def(&kinds.core, unlisted, &url_problems);
    // No slug field; a Private type may have pages (gated content).
    try std.testing.expectEqual(@as(u32, 1), url_problems.len);

    var sluggable: field.Problems = .{};
    var listed = titled;
    listed.kind = .record;
    listed.url = "hotels";
    listed.public = true;
    listed.fields = &.{.{
        .name = "slug",
        .label = "Slug",
        .kind = "slug",
    }};
    listed.title_field = "";
    validate_def(&kinds.core, listed, &sluggable);
    try std.testing.expect(sluggable.is_empty());

    var settings_problems: field.Problems = .{};
    listed.kind = .settings;
    validate_def(&kinds.core, listed, &settings_problems);
    try std.testing.expectEqual(@as(u32, 1), settings_problems.len);
}

test "a type reaches its own app, and the apps it is shared with" {
    const global: Def = .{
        .handle = "country",
        .name = "Country",
        .fields = &.{},
    };
    try std.testing.expect(reached_by(global, "www"));
    try std.testing.expect(reached_by(global, "shop"));

    var stock = global;
    stock.app = "warehouse";
    try std.testing.expect(reached_by(stock, "warehouse"));
    try std.testing.expect(!reached_by(stock, "www"));

    stock.shared = .{
        .apps = &.{"www"},
    };
    try std.testing.expect(reached_by(stock, "www"));
    try std.testing.expect(!reached_by(stock, "portal"));

    var listed = global;
    listed.shared = .{
        .apps = &.{"www"},
    };
    try std.testing.expect(reached_by(listed, "www"));
    try std.testing.expect(!reached_by(listed, "shop"));

    var problems: field.Problems = .{};
    var wrong = stock;
    wrong.app = "Warehouse";
    wrong.shared = .{
        .apps = &.{ "www", "www" },
    };
    validate_def(&kinds.core, wrong, &problems);
    try std.testing.expectEqual(@as(u32, 2), problems.len);
}

test "malformed definitions are rejected before internal field assumptions" {
    const cases = [_]Def{
        .{
            .handle = "post",
            .name = "Post",
            .fields = &(@as([field.fields_max + 1]field.Def, @splat(test_post.fields[0]))),
        },
        .{
            .handle = "post",
            .name = "Post",
            .fields = test_post.fields,
            .title_field = &@as([65]u8, @splat('x')),
        },
        .{
            .handle = "post",
            .name = "Post",
            .fields = &.{
                .{
                    .name = &@as([65]u8, @splat('x')),
                    .label = "X",
                    .kind = "string",
                },
            },
        },
        .{
            .handle = "post",
            .name = "Post",
            .fields = &.{
                .{
                    .name = "x",
                    .label = "X",
                    .kind = &@as([kinds.string_len_max + 1]u8, @splat('x')),
                },
            },
        },
        .{
            .handle = "post",
            .name = "Post",
            .fields = &.{
                .{
                    .name = "x",
                    .label = "X",
                    .kind = "number",
                    .options = .{
                        .choices = &@as([field.choices_max + 1][]const u8, @splat("1")),
                    },
                },
            },
        },
        .{
            .handle = "post",
            .name = "Post",
            .fields = &.{
                .{
                    .validation = .{
                        .min = std.math.nan(f64),
                    },
                    .name = "x",
                    .label = "X",
                    .kind = "number",
                },
            },
        },
    };

    for (cases) |def| {
        var problems: field.Problems = .{};
        validate_def(&kinds.core, def, &problems);
        try std.testing.expect(!problems.is_empty());
    }
}

/// Sensitive data the type keeps: its title and slug stay readable (lists and addresses show
/// them), and no sealed value is searched, unique or sorted by. A reference is never sealed.
fn validate_sealed(known: []const kinds.Kind, def: Def, problems: *field.Problems) void {
    std.debug.assert(def.fields.len <= field.fields_max);
    std.debug.assert(problems.len <= field.problems_max);

    const vaulted = def.kind != .media and def.vault != null;
    const end_to_end = vaulted and def.vault.?.encrypted == .end_to_end;
    const whole = vaulted;

    for (def.fields) |one| {
        const plain = std.mem.eql(u8, one.name, def.title_field) or
            std.mem.eql(u8, one.name, "slug");

        if (plain) {
            if (one.encrypted) {
                problems.add(one.name, "the title and the slug stay readable; keep the " ++
                    "sensitive value in another field");
            }

            continue;
        }

        const kind = kinds.find(known, one.kind) orelse continue;

        if (end_to_end) {
            if (one.encrypted or one.lookup) {
                problems.add(one.name, "the sender seals all but the title of a record " ++
                    "sealed end to end; nothing here can find it by a value");
            }

            if (kind.storage == .ref) {
                problems.add(one.name, "a record sealed end to end holds no references: " ++
                    "they would be sealed where nothing here can follow them");
            }
        }

        if (!whole or kind.storage == .ref) {
            continue;
        }

        if (one.searchable or one.validation.unique or (one.sortable orelse false)) {
            problems.add(one.name, "sensitive data is never searched, unique or sorted by");
        }
    }
}
