//! Core's reading of a plugin's `publr.record.define` types, in its own shapes: each content
//! type's declaration, each internal record's collection, and the `.register_fields` groups
//! (`publr/plugin/record_define.zig` is what a plugin writes).
const std = @import("std");
const vault_model = @import("../../publr/model/vault.zig");
const content_type = @import("../../model/content_type.zig");
const field_model = @import("../../model/field.zig");
const internal_record = @import("../../model/internal_record.zig");
const conditions = @import("../../model/conditions.zig");
const record_define = @import("../../publr/plugin/record_define.zig");
const plugin_define = @import("../../publr/plugin/define.zig");
const record_flow = @import("../../publr/plugin/record_flow.zig");
const record_menu = @import("record_menu.zig");
const field_kind_define = @import("../../publr/plugin/field_kind_define.zig");
const remote_fields = @import("remote_fields.zig");
const field_defs = @import("records/fields.zig");
const listed = @import("records/listed.zig");

const Scope = record_define.Scope;
const label_of = record_define.label_of;
const overrides_named = record_define.overrides_named;
const field_branches_max = record_define.field_branches_max;
const own_plugin = field_defs.own_plugin;
const apply = field_defs.apply;
const kind_of = field_defs.kind_of;
const places_of = field_defs.places_of;
const is_rows = field_defs.is_rows;
const is_list = remote_fields.is_list;
const title_field_of = listed.title_field_of;
const indexed_of = listed.indexed_of;
const status_ids_of = listed.status_ids_of;
const flow_of = listed.flow_of;

pub const field_of = field_defs.field_of;
pub const statuses_of = listed.statuses_of;

/// A record's declaration as its own declaration: worked out where it is first read, each
/// record on its own, however many a plugin has.
pub fn Declared(comptime Definition: type, comptime Docs: type) type {
    return struct {
        pub const def = content_type_of(Definition, Docs);
    };
}

/// A content type record's declaration, its words from the doc comments.
pub fn content_type_of(comptime Definition: type, comptime Docs: type) content_type.Def {
    comptime {
        std.debug.assert(!Definition.is_internal);

        const options = Definition.given;
        const Options = @TypeOf(options);
        const Document = Definition.Doc;
        const name = Definition.type_name;
        _ = plugin_define.words(Docs, @typeName(Document)) orelse
            @compileError("record " ++ name ++ ": " ++ @typeName(Document) ++ " needs a `///` " ++
                "comment: its first line is the type's name, the rest what it is for");
        const label = label_of(plugin_define.first(Docs, @typeName(Document)).?);
        const description = plugin_define.rest(Docs, @typeName(Document)).?;

        record_define.words_fit("record " ++ name, label, description);

        var fields: []const field_model.Def = &.{};

        // Each field copies its overrides, its options' and its validation's parts, once.
        @setEvalBranchQuota(1000 + std.meta.fieldNames(Document).len * field_branches_max);

        overrides_named(Document, name, options);

        const vault = vault_of(name, options, Definition.record_kind);
        const rule = vault_rule_of(name, options, vault);
        const title = title_field_of(Document, options);

        for (std.meta.fieldNames(Document)) |field_name| {
            const made = field_of(Definition, Docs, field_name);

            if (made.lookup and rule.operation.len > 0) {
                @compileError("record " ++ name ++ ", field " ++ made.name ++ ": `.lookup` " ++
                    "needs one vault's key, and `.vault_rule` chooses one record by record");
            }

            if (made.lookup and !made.encrypted) {
                @compileError("record " ++ name ++ ", field " ++ made.name ++ ": `.lookup` " ++
                    "finds a sealed value by its exact value; give `.encrypted = true` too");
            }

            const whole = (vault != null or rule.operation.len > 0) and
                Definition.record_kind != .media;
            const sealed = whole or made.encrypted;
            const kept = if (sealed) sealed_field(name, title, made) else made;

            fields = fields ++ [_]field_model.Def{kept};
        }

        return .{
            .handle = name,
            .name = label,
            .description = description,
            .public = @hasField(Options, "public") and options.public,
            .roles = if (@hasField(Options, "roles")) options.roles else &.{},
            .access = access_of(name, options),
            .sign_in_message = if (@hasField(Options, "sign_in_message"))
                options.sign_in_message
            else
                "",
            .access_message = if (@hasField(Options, "access_message"))
                options.access_message
            else
                "",
            .url = if (@hasField(Options, "url")) options.url else "",
            .editor = if (@hasField(Options, "editor")) options.editor else "form",
            .plural_name = if (@hasField(Options, "plural_name")) options.plural_name else "",
            .icon = record_menu.icon_of(Definition) orelse "",
            .kind = Definition.record_kind,
            .vault = vault,
            .vault_rule = rule.operation,
            .vault_choices = rule.choices,
            .system = true,
            .title_field = title_field_of(Document, options),
            .fields = fields,
            .statuses = status_ids_of(Definition),
            .flow = flow_of(Definition, Docs),
            .menu = record_menu.menu_of(Definition),
            .view = record_menu.view_of(Definition, record_flow.status_id, fields),
            .taxonomies = taxonomies_of(Definition),
        };
    }
}

/// `.vault = Applicants`: the vault a media type's files are sealed in; `.encrypted = true`
/// is `.vault = publr.vault.system`.
fn vault_of(
    comptime name: []const u8,
    options: anytype,
    comptime kind: content_type.Kind,
) ?vault_model.Vault {
    comptime {
        const Options = @TypeOf(options);
        const encrypted = @hasField(Options, "encrypted") and options.encrypted;

        if (encrypted and @hasField(Options, "vault")) {
            @compileError("record " ++ name ++ ": `.encrypted = true` is `.vault = " ++
                "publr.vault.system`; give one of them");
        }

        if (!@hasField(Options, "vault") and !encrypted) {
            return null;
        }

        if (kind == .component) {
            @compileError("record " ++ name ++ ": a component holds no records to seal");
        }

        const vault: vault_model.Vault = if (encrypted) vault_model.system else options.vault;

        if (kind != .media and vault.encrypted == .end_to_end) {
            @compileError("record " ++ name ++ ": records sealed end to end are not built " ++
                "yet; `.encrypted = true` (or a vault `.encrypted = .at_rest`) seals them at rest");
        }

        if (!vault_model.valid_name(vault.name)) {
            @compileError("record " ++ name ++ ": `.vault` takes `publr.vault.system` or a " ++
                "vault from `publr.vault.define`");
        }

        return vault;
    }
}

const Rule = struct {
    operation: []const u8 = "",
    choices: []const vault_model.Vault = &.{},
};

/// `.vault_rule = "sealed_interview"` with `.vaults = &.{ Clinic, publr.vault.system }`: one
/// of the plugin's own operations decides, record by record, which of the vaults a record
/// goes into, if any. Never with `.vault` or `.encrypted`, which seal every record.
fn vault_rule_of(
    comptime name: []const u8,
    options: anytype,
    comptime vault: ?vault_model.Vault,
) Rule {
    comptime {
        const Options = @TypeOf(options);
        const ruled = @hasField(Options, "vault_rule");

        if (ruled != @hasField(Options, "vaults")) {
            @compileError("record " ++ name ++ ": `.vault_rule` and `.vaults` go together: " ++
                "the operation choosing, and the vaults it may choose");
        }

        if (!ruled) {
            return .{};
        }

        if (vault != null) {
            @compileError("record " ++ name ++ ": `.vault_rule` chooses record by record; " ++
                "`.vault` and `.encrypted` seal every record. Give one of them");
        }

        const operation: []const u8 = options.vault_rule;

        if (operation.len == 0 or std.mem.indexOfScalar(u8, operation, '.') != null) {
            @compileError("record " ++ name ++ ": `.vault_rule` names one of the plugin's " ++
                "own operations, without its name: `sealed_interview`");
        }

        const dot = std.mem.indexOfScalar(u8, name, '.') orelse
            @compileError("record " ++ name ++ ": a type with `.vault_rule` is a plugin's");
        var choices: []const vault_model.Vault = &.{};

        for (options.vaults) |choice| {
            const one: vault_model.Vault = choice;

            if (one.encrypted != .at_rest) {
                @compileError("record " ++ name ++ ": `.vaults` holds vaults sealed at rest; " ++
                    "records sealed end to end are not built yet");
            }

            choices = choices ++ &[_]vault_model.Vault{one};
        }

        if (choices.len == 0) {
            @compileError("record " ++ name ++ ": `.vaults` names at least one vault");
        }

        const done = choices;

        return .{
            .operation = name[0..dot] ++ "." ++ operation,
            .choices = done,
        };
    }
}

/// A field of a type in a vault, its values sealed: never searched, filtered, sorted or kept
/// unique (the database sees only sealed bytes). The title and the slug stay plain, and so do
/// references (ids). Asking for any of it on a sealed field does not build.
fn sealed_field(
    comptime type_name: []const u8,
    comptime title: []const u8,
    comptime made: field_model.Def,
) field_model.Def {
    comptime {
        if (std.mem.eql(u8, made.name, title) or std.mem.eql(u8, made.name, "slug")) {
            if (made.encrypted) {
                @compileError("record " ++ type_name ++ ", field " ++ made.name ++ ": the " ++
                    "title and the slug stay plain (lists and addresses show them); keep " ++
                    "the sensitive value in another field");
            }

            return made;
        }

        const kinds = @import("../../model/kinds.zig");

        if (kinds.find(&kinds.core, made.kind)) |kind| {
            if (kind.storage == .ref) {
                return made;
            }
        }

        const at = "record " ++ type_name ++ ", field " ++ made.name ++ ": its values are " ++
            "sealed, so it ";

        if (made.searchable) {
            @compileError(at ++ "can't be searched; leave `.searchable` off");
        }

        if (made.validation.unique) {
            @compileError(at ++ "can't be kept unique; leave `.unique` off");
        }

        if (made.sortable orelse false) {
            @compileError(at ++ "can't be sorted by; leave `.sortable` off");
        }

        var kept = made;

        // Found only by its exact value, through its fingerprint, when it has `.lookup`.
        kept.filterable = made.lookup;
        kept.sortable = false;

        return kept;
    }
}

/// `.access = &.{ "signed_in", "role:courses.student" }`: who besides anyone (that is
/// `.public`) reads the type's live records by default, checked as it compiles.
fn access_of(comptime name: []const u8, options: anytype) []const []const u8 {
    comptime {
        const Options = @TypeOf(options);

        if (!@hasField(Options, "access")) {
            return &.{};
        }

        const access_model = @import("../../model/access.zig");

        for (options.access) |who| {
            if (!access_model.valid_default(who)) {
                @compileError("record " ++ name ++ ": `.access` lists `signed_in`, " ++
                    "`role:<name>`, `person:<user id>`, `field:<name>`, " ++
                    "`rule:<plugin>.<rule>` or `<plugin>:<key>` (anyone is `.public = true`), " ++
                    "not `" ++ who ++ "`");
            }
        }

        return options.access;
    }
}

/// `.taxonomies = &.{ "blog.topic", "tags" }`: the type's own taxonomies by handle, there
/// while the plugin declares them.
fn taxonomies_of(comptime Definition: type) []const content_type.Classified {
    comptime {
        const options = Definition.given;
        var list: []const content_type.Classified = &.{};

        if (!@hasField(@TypeOf(options), "taxonomies")) {
            return list;
        }

        if (options.taxonomies.len > content_type.taxonomies_max) {
            @compileError("record " ++ Definition.type_name ++ ": at most 64 taxonomies");
        }

        for (options.taxonomies) |handle| {
            if (!content_type.valid_handle(handle)) {
                @compileError("record " ++ Definition.type_name ++ ": `.taxonomies` names " ++
                    "taxonomies by handle, `blog.topic` or `tags`: " ++ handle);
            }

            for (list) |earlier| {
                if (std.mem.eql(u8, earlier.taxonomy, handle)) {
                    @compileError("record " ++ Definition.type_name ++ ": `.taxonomies` " ++
                        "names " ++ handle ++ " twice");
                }
            }

            list = list ++ [_]content_type.Classified{.{
                .taxonomy = handle,
                .locked = true,
            }};
        }

        const done = list;

        return done;
    }
}

/// `.register_fields` entries: field groups on users, media or any type, placed by
/// `.location` (core's rules, groups of rules as ACF writes them), named under the plugin.
pub fn field_groups_of(comptime Plugin: type) []const content_type.Def {
    comptime {
        const plugin = Plugin.manifest.name;
        var groups: []const content_type.Def = &.{};

        std.debug.assert(plugin.len > 0);

        for (Plugin.options.register_fields, 0..) |entry, index| {
            const Fields = entry.fields;
            const handle = group_handle(Plugin, index);

            for (groups) |earlier| {
                if (std.mem.eql(u8, earlier.handle, handle)) {
                    @compileError("plugin " ++ plugin ++ ": two `.register_fields` groups are " ++
                        "both kept as " ++ handle ++ ", and a group's name is its key on every " ++
                        "type and account it is placed on: give one a `.name` of its own");
                }
            }

            const Pseudo = struct {
                pub const Doc = Fields;
                pub const type_name = handle;
                pub const owner_plugin = Plugin.manifest.name;
                pub const own_kinds = field_kind_define.definitions_of(Plugin);
                pub const given = .{
                    .name = handle,
                };
            };
            _ = plugin_define.words(Plugin.docs, @typeName(Fields)) orelse
                @compileError("plugin " ++ plugin ++ ": " ++ @typeName(Fields) ++ " needs a " ++
                    "`///` comment: the group's name in the admin");
            const group_label = label_of(plugin_define.first(Plugin.docs, @typeName(Fields)).?);

            record_define.words_fit("field group " ++ handle, group_label, "");

            var fields: []const field_model.Def = &.{};

            for (std.meta.fieldNames(Fields)) |field_name| {
                fields = fields ++ [_]field_model.Def{field_of(Pseudo, Plugin.docs, field_name)};
            }

            groups = groups ++ [_]content_type.Def{.{
                .handle = handle,
                .name = group_label,
                .fields = fields,
                .group = .{
                    .location = location_of(entry.location),
                },
            }};
        }

        const done = groups;

        return done;
    }
}

/// The name the plugin's `index`th `.register_fields` group is kept under: its `.name`, the
/// plugin's own or one under it (`restaurant_menu`); without one, `<plugin>` for the first
/// group and `<plugin>_<index>` for the others, as they have always been kept, so the values
/// already stored under them stay theirs.
pub fn group_handle(comptime Plugin: type, comptime index: u32) []const u8 {
    comptime {
        const plugin = Plugin.manifest.name;
        const entry = Plugin.options.register_fields[index];

        std.debug.assert(plugin.len > 0);

        if (!@hasField(@TypeOf(entry), "name")) {
            const numbered = plugin ++ "_" ++ std.fmt.comptimePrint("{d}", .{index});

            return if (index == 0) plugin else numbered;
        }

        const name: []const u8 = entry.name;
        const under = std.mem.eql(u8, name, plugin) or
            (name.len > plugin.len + 1 and std.mem.startsWith(u8, name, plugin) and
                name[plugin.len] == '_');

        if (!under or !field_model.valid_name(name) or name.len > content_type.handle_len_max) {
            @compileError("plugin " ++ plugin ++ ": a `.register_fields` group's `.name` is " ++
                plugin ++ " or starts with " ++ plugin ++ "_, then [a-z0-9_], up to 64 " ++
                "characters: " ++ name);
        }

        return name;
    }
}

/// A field group's `.location` as written, `.{ .{ .rules = .{ .{ .field, .value } } } }`, as
/// core's rules: groups of rules, any group matching.
fn location_of(comptime given: anytype) conditions.Set {
    comptime {
        var groups: []const conditions.Group = &.{};

        std.debug.assert(given.len <= conditions.groups_max);

        for (0..given.len) |index| {
            const group = given[index];
            var rules: []const conditions.Rule = &.{};

            for (0..group.rules.len) |position| {
                const rule = group.rules[position];

                rules = rules ++ [_]conditions.Rule{.{
                    .field = rule.field,
                    .operator = if (@hasField(@TypeOf(rule), "operator")) rule.operator else .equal,
                    .value = if (@hasField(@TypeOf(rule), "value")) rule.value else "",
                }};
            }

            const kept = rules;

            groups = groups ++ [_]conditions.Group{.{
                .rules = kept,
            }};
        }

        const done = groups;

        return done;
    }
}

/// An internal record's collection.
pub fn collection_of(comptime Definition: type) internal_record.Collection {
    comptime {
        std.debug.assert(Definition.is_internal);

        const options = Definition.given;
        const Options = @TypeOf(options);
        const scope: Scope = if (@hasField(Options, "scope")) options.scope else .project;

        return .{
            .kind = Definition.stored_name,
            .indexed = indexed_of(options) ++ unique_unindexed(Definition),
            .append_only = @hasField(Options, "append_only") and options.append_only,
            .expires = if (@hasField(Options, "expires")) expires_of(options.expires) else null,
            .shared = scope == .project,
            .fields = remote_fields.declared_of(
                Definition.type_name,
                Definition.Doc,
            ),
            .rules = rules_of(Definition),
            .computed = @import("../../publr/plugin/record_computed.zig").names_of(Definition),
        };
    }
}

/// An internal record's top-level fields with rules: those `.fields` gives a `.validation`,
/// and every provider field (its value names a provider of its contract).
fn rules_of(comptime Definition: type) []const field_model.Def {
    comptime {
        const Document = Definition.Doc;
        const given = Definition.given;
        var rules: []const field_model.Def = &.{};

        std.debug.assert(Definition.is_internal);

        for (std.meta.fieldNames(Document), std.meta.fieldTypes(Document)) |name, Field| {
            const optional = @typeInfo(Field) == .optional;
            const Inner = if (optional) @typeInfo(Field).optional.child else Field;
            const overrides = if (@hasField(@TypeOf(given), "fields") and
                @hasField(@TypeOf(given.fields), name))
                @field(given.fields, name)
            else
                .{};
            const provider = @import("../../publr/provider_ref.zig").is_provider_ref(Inner);

            // Worked out by its plugin, never written by a caller: no rule to check.
            if (@import("../../publr/plugin/record_computed.zig").is_computed(Definition, name)) {
                continue;
            }

            const shown_to_some = @hasField(@TypeOf(overrides), "visibility");

            if (!provider and !shown_to_some and !@hasField(@TypeOf(overrides), "validation")) {
                continue;
            }

            var def: field_model.Def = .{
                .name = name,
                .label = name,
                .kind = if (@hasField(@TypeOf(overrides), "kind"))
                    overrides.kind
                else
                    kind_of(Definition.type_name, name, Inner),
                .locked = true,
                .many = is_list(Inner) and !is_rows(Inner),
            };

            def.options.number.decimals = places_of(Inner);

            if (provider) {
                def.options.provider = .{
                    .contract = Inner.provider_contract,
                };
            }

            apply(Definition.type_name, &def, overrides);

            // Its plugin reads it whoever else may not.
            if (field_model.hidden(def.visibility)) {
                def.visibility.plugin = own_plugin(Definition.type_name);
            }

            const done = def;

            rules = rules ++ [_]field_model.Def{done};
        }

        const kept = rules;

        return kept;
    }
}

/// A unique field `.indexed` leaves out: indexed too, as it is found by its value.
fn unique_unindexed(comptime Definition: type) []const []const u8 {
    comptime {
        const indexed = indexed_of(Definition.given);
        var names: []const []const u8 = &.{};

        std.debug.assert(Definition.is_internal);

        for (rules_of(Definition)) |rule| {
            if (!rule.validation.unique) {
                continue;
            }

            for (indexed) |name| {
                if (std.mem.eql(u8, name, rule.name)) {
                    break;
                }
            } else {
                names = names ++ [_][]const u8{rule.name};
            }
        }

        const done = names;

        return done;
    }
}

/// `.expires = .{ .after_days = 30, .from = .updated }` as written; `.from` is `.updated`
/// when left out.
fn expires_of(comptime given: anytype) internal_record.Expires {
    comptime {
        if (given.after_days == 0) {
            @compileError("`.expires.after_days` is 1 or more");
        }

        return .{
            .after_days = given.after_days,
            .from = if (@hasField(@TypeOf(given), "from")) given.from else .updated,
        };
    }
}

test {
    _ = @import("records/tests.zig");
}
