const std = @import("std");
const public_operation = @import("../publr/operation.zig");
const held_of = @import("../model/sandboxed_plugin.zig").held_of;
const host_of = @import("plugin/context.zig").host_of;
const plugin_define = @import("plugin/bound.zig");
const taxonomy_kept = @import("plugin/taxonomies.zig");
const permission_model = @import("../model/permission.zig");
const job_define = @import("../publr/plugin/job_define.zig");
const webhook_define = @import("../publr/plugin/webhook_define.zig");
const hook_define = @import("../publr/plugin/hook_define.zig");
const operation_define = @import("../publr/plugin/operation_define.zig");
const remote_contract = @import("plugin/remote_contract.zig");
const sdk = @import("../sdk.zig");
const plugin_context = @import("plugin/context.zig");
const plugin_types = @import("plugin/types.zig");
const content_type = @import("../model/content_type.zig");
const field = @import("../model/field.zig");
const kinds = @import("../model/kinds.zig");
const role = @import("../model/role.zig");
const user_type = @import("../model/user_type.zig");
const owned_name = @import("../model/owned_name.zig");
const sign_in_model = @import("../model/sign_in.zig");
const runtime = @import("plugin/sandboxed.zig");
const db = @import("../lib/db.zig");

pub const PluginCtx = plugin_context.PluginCtx;
const field_group_model = @import("../model/field_group.zig");
const location_rule_define = @import("plugin/location_rules.zig");
const column_define = @import("plugin/column_define.zig");
const Json = @import("../publr/operation.zig").Json;
pub const types = plugin_types;
/// One registration: `pub const plugin = publr.plugin.define(manifest, options)`.
pub const define = plugin_define.define;
pub const Bind = plugin_define.Bind;
pub const ContentTypeDef = content_type.Def;
const DeclaredType = plugin_types.Declared;
pub const InternalCollection = @import("../model/internal_record.zig").Collection;
/// An internal record collection with the plugin that declared it.
pub const OwnedCollection = struct {
    owner: []const u8,
    collection: InternalCollection,
};
pub const Role = role.Declared;
/// A type of user a plugin registers, in `.user_types`: `.{ .name, .label, .apps }`.
pub const UserType = user_type.Declared;
pub const SignInProvider = sign_in_model.Declared;
/// What a plugin declares to run in the sandbox: see `plugin/sandboxed.zig`.
pub const Limits = runtime.Limits;
pub const Entry = runtime.Entry;
pub const runtime_entries = runtime.runtime_entries;
pub const HookIn = runtime.HookIn;
pub const HookOut = runtime.HookOut;
pub const route = @import("plugin/route.zig");
pub const Route = route.Route;
pub const OperatorCommand = route.OperatorCommand;
pub const admin_slots = @import("../publr/plugin/admin_slots.zig");
pub const dimensions = @import("plugin/dimensions.zig");
pub const Translation = @import("../publr/plugin/translation.zig").Translation;
pub const Grammar = @import("../publr/plugin/translation.zig").Grammar;
pub const Word = @import("../publr/plugin/translation.zig").Word;

/// A translation and the plugin that brings it.
pub const OwnedTranslation = struct {
    plugin: []const u8,
    /// Whose words it translates: the plugin a translation plugin names in `.translates`
    /// (`publr` for core's), or an app's own.
    domain: []const u8,
    /// An app's own words, the site's: they win over a plugin's translation of the same
    /// text, and where the two differ Health lists it.
    site_own: bool = false,
    translation: Translation,
};

pub const RowAction = admin_slots.RowAction;
pub const Page = admin_slots.Page;
pub const Panel = admin_slots.Panel;

/// A panel and the plugin it is of.
pub const OwnedPanel = struct {
    plugin: []const u8,
    panel: Panel,
};

/// A bar and the plugin it is of.
pub const OwnedBar = struct {
    plugin: []const u8,
    bar: @import("../publr/plugin/admin_slots.zig").Bar,
};

/// A page and the plugin it is of.
pub const OwnedPage = struct {
    plugin: []const u8,
    page: Page,
    /// The plugin's words, where its form finds those of its values.
    docs: type,
};
pub const state = @import("plugin/state.zig");
pub const depends_on = @import("plugin/depends_on.zig");
pub const Process = state.Process;
pub const guest = @import("plugin/guest.zig");
pub const content_types_max: u32 = 64;

pub const name_len_max: u32 = 64;
/// Compiled-in plugins, as many as a site may have installed: translation plugins count too.
pub const plugins_max: u32 = 500;

/// Whose admin it is, as a plugin's `admin_brand(ctx)` says: its name in the window's title
/// and its mark in the rail. Empty is Publr's.
pub const AdminBrand = @import("../publr/extend/admin.zig").AdminBrand;

pub fn validate(comptime Plugin: type) void {
    comptime {
        const label = @typeName(Plugin);

        const manifest = Plugin.manifest;
        assert_name(manifest.name, label);

        for (plugin_define.get(Plugin, "operations")) |Operation| {
            sdk.operation.validate(Operation);

            if (!@import("plugin_access.zig").own(manifest.name, Operation.name)) {
                @compileError("plugin " ++ manifest.name ++ ": operation " ++ Operation.name ++
                    " is outside its namespace, `" ++ manifest.name ++ ".<verb>`");
            }
        }

        const operations = plugin_define.get(Plugin, "operations");

        job_define.names_apart(manifest.name, operations, jobs_of(Plugin));

        for (plugin_define.get(Plugin, "middleware")) |Middleware| {
            sdk.hooks.validate(Middleware);
        }

        const internal_record = @import("../model/internal_record.zig");

        if (internal_record.problem(plugin_define.get(Plugin, "internal_records"))) |message| {
            @compileError("plugin " ++ manifest.name ++ ": " ++ message);
        }

        validate_entries(Plugin, manifest.name);

        const known: []const kinds.Kind = &kinds.core ++ field_kinds_of(Plugin);

        for (plugin_define.get(Plugin, "content_types")) |def| {
            var problems: field.Problems = .{};
            content_type.validate_def(known, def, &problems);

            if (!problems.is_empty()) {
                @compileError("plugin " ++ manifest.name ++ ": content type " ++ def.handle ++
                    ": " ++ problems.items[0].message);
            }

            // Its own taxonomies on its own types are declared beside them.
            for (def.taxonomies) |classified| {
                const own = std.mem.startsWith(u8, classified.taxonomy, manifest.name ++ ".");

                if (own and !declares_taxonomy(Plugin, classified.taxonomy)) {
                    @compileError("plugin " ++ manifest.name ++ ": " ++ def.handle ++ " is " ++
                        "filed under " ++ classified.taxonomy ++ ", which `.taxonomies` " ++
                        "does not declare");
                }
            }
        }

        for (plugin_define.get(Plugin, "taxonomies")) |def| {
            var problems: field.Problems = .{};
            content_type.validate_def(known, def, &problems);
            @import("../model/taxonomy.zig").validate_def(def, &problems);

            if (!problems.is_empty()) {
                @compileError("plugin " ++ manifest.name ++ ": taxonomy " ++ def.handle ++
                    ": " ++ problems.items[0].message);
            }
        }
    }
}

fn declares_taxonomy(comptime Plugin: type, comptime handle: []const u8) bool {
    comptime {
        std.debug.assert(handle.len > 0);

        for (plugin_define.get(Plugin, "taxonomies")) |def| {
            if (std.mem.eql(u8, def.handle, handle)) {
                return true;
            }
        }

        return false;
    }
}

/// The optional single declaration: `bootstrap`.
fn validate_entries(comptime Plugin: type, comptime name: []const u8) void {
    comptime {
        std.debug.assert(name.len > 0);
        std.debug.assert(@hasDecl(Plugin, "manifest"));

        if (plugin_define.has(Plugin, "bootstrap")) {
            const Bootstrap = @TypeOf(plugin_define.get(Plugin, "bootstrap"));
            const expected = fn (*PluginCtx) public_operation.Error!void;

            if (Bootstrap != expected) {
                @compileError("plugin " ++ name ++ ": `bootstrap` is " ++
                    "`pub fn bootstrap(ctx: *publr.Ctx) publr.Error!void`");
            }
        }
    }
}

/// The content types a plugin declares; created or updated when the database opens.
/// The field kinds a plugin brings, each named under the plugin (`geo.point`).
pub fn field_kinds_of(comptime Plugin: type) []const kinds.Kind {
    comptime {
        std.debug.assert(@hasDecl(Plugin, "manifest"));

        if (!plugin_define.has(Plugin, "field_kinds")) {
            return &.{};
        }

        const list: []const kinds.Kind = plugin_define.get(Plugin, "field_kinds");
        const prefix = Plugin.manifest.name ++ ".";

        std.debug.assert(list.len <= kinds.kinds_max);

        for (list) |kind| {
            if (!std.mem.startsWith(u8, kind.id, prefix)) {
                @compileError("plugin " ++ Plugin.manifest.name ++ ": field kind " ++ kind.id ++
                    " must be named " ++ prefix ++ "<name>");
            }
        }

        return list;
    }
}

/// What a compiled-in plugin holds: everything its `.permissions` ask for, as asked, and
/// its own content types.
pub fn grants_of(comptime Plugin: type) sdk.PluginGrants {
    comptime {
        const Ask = @import("../model/sandboxed_plugin.zig").Ask;
        const declared = plugin_define.has(Plugin, "permissions");
        const asks: []const Ask = if (declared) plugin_define.get(Plugin, "permissions") else &.{};
        var held: []const permission_model.Held = &.{};
        var own: []const []const u8 = &.{};

        std.debug.assert(Plugin.manifest.name.len > 0);

        for (asks) |ask| {
            held = held ++ &[_]permission_model.Held{held_of(&ask)};
        }

        for (plugin_define.get(Plugin, "content_types")) |def| {
            own = own ++ &[_][]const u8{def.handle};
        }

        // Its taxonomies are its own as its types are: their terms need no permission.
        for (plugin_define.get(Plugin, "taxonomies")) |def| {
            own = own ++ &[_][]const u8{def.handle};
        }

        const done_held = held;
        const done_own = own;

        return .{
            .name = Plugin.manifest.name,
            .access = .{
                .held = done_held,
                .own_types = done_own,
                .depends_on = plugin_define.get(Plugin, "depends_on"),
                .compatible_with = plugin_define.get(Plugin, "compatible_with"),
                .secrets = @import("plugin/secret_define.zig").declared_of(Plugin),
                .remotes = @import("plugin/remote_contract.zig").uses_of(Plugin),
                .contracts = contract_names_of(Plugin),
            },
        };
    }
}

/// The names of the contracts a compiled-in plugin owns: their providers' operations are
/// its to call, as an installed plugin's are.
fn contract_names_of(comptime Plugin: type) []const []const u8 {
    comptime {
        const owned = @import("published.zig").of(Plugin).contracts;
        var names: [owned.len][]const u8 = undefined;

        std.debug.assert(owned.len <= 64);

        for (owned, &names) |interface, *name| {
            name.* = interface.name;
        }

        const done = names;

        return &done;
    }
}

/// What a plugin uses of other plugins, `.remotes = &.{ Reserve, Variant, OutOfStock }`:
/// `publr.remote.operation`, `publr.remote.record` and `publr.remote.event`.
pub fn remotes_of(comptime Plugin: type) []const type {
    comptime {
        std.debug.assert(@hasDecl(Plugin, "manifest"));

        if (!plugin_define.has(Plugin, "remotes")) {
            return &.{};
        }

        const list: []const type = plugin_define.get(Plugin, "remotes");

        for (list) |Used| {
            const known = @hasDecl(Used, "remote") or @hasDecl(Used, "remote_record") or
                @hasDecl(Used, "remote_event");

            if (!known) {
                @compileError("plugin " ++ Plugin.manifest.name ++ ": `remotes` lists only " ++
                    "`publr.remote.operation`, `publr.remote.record` and `publr.remote.event`");
            }
        }

        return list;
    }
}

/// A remote's name: the operation's, the record type's or the event's.
pub fn remote_name(comptime Used: type) []const u8 {
    comptime {
        std.debug.assert(@typeInfo(Used) == .@"struct");

        if (@hasDecl(Used, "remote_record")) {
            return Used.remote_record;
        }

        if (@hasDecl(Used, "remote_event")) {
            return Used.remote_event;
        }

        return Used.name;
    }
}

pub fn custom_fields_of(comptime Plugin: type) []const ContentTypeDef {
    comptime {
        std.debug.assert(@hasDecl(Plugin, "manifest"));

        if (!plugin_define.has(Plugin, "custom_fields")) {
            return &.{};
        }

        const list: []const ContentTypeDef = plugin_define.get(Plugin, "custom_fields");

        std.debug.assert(list.len <= content_types_max);

        for (list) |def| {
            if (def.group.location.len == 0) {
                @compileError("plugin " ++ Plugin.manifest.name ++ ": custom field group " ++
                    def.handle ++ " needs its location (destination user or media)");
            }
        }

        return list;
    }
}

pub fn assert_name(comptime name: []const u8, comptime label: []const u8) void {
    comptime {
        if (name.len == 0 or name.len > name_len_max) {
            @compileError("plugin " ++ label ++ ": `manifest.name` must be 1 to 64 characters");
        }

        for (name, 0..) |char, index| {
            const lower = char >= 'a' and char <= 'z';
            const digit = char >= '0' and char <= '9';
            const ok = lower or char == '_' or (digit and index > 0);

            if (!ok) {
                const rule = ": `manifest.name` is [a-z][a-z0-9_]*: ";
                @compileError("plugin " ++ label ++ rule ++ name);
            }
        }
    }
}

/// The roles a plugin declares: a new name is a new role, granting nothing until its
/// operations or an administrator say; the name of one there already changes nothing.
pub fn roles_of(comptime Plugin: type) []const Role {
    comptime {
        std.debug.assert(@hasDecl(Plugin, "manifest"));

        if (!plugin_define.has(Plugin, "roles")) {
            return &.{};
        }

        const list: []const Role = plugin_define.get(Plugin, "roles");

        std.debug.assert(list.len <= role.roles_max);

        for (list) |declared| {
            if (!role.valid_name(declared.name)) {
                @compileError("plugin " ++ Plugin.manifest.name ++ ": role " ++ declared.name ++
                    ": a name is [a-z][a-z0-9_]*, 1 to 96 characters");
            }
        }

        return list;
    }
}

/// The types of user a plugin registers (`.user_types`), each marked with the plugin.
pub fn user_types_of(comptime Plugin: type) []const user_type.Declared {
    comptime {
        std.debug.assert(@hasDecl(Plugin, "manifest"));

        if (!plugin_define.has(Plugin, "user_types")) {
            return &.{};
        }

        const given: []const user_type.Declared = plugin_define.get(Plugin, "user_types");
        var list: []const user_type.Declared = &.{};

        for (given) |declared| {
            var owned = declared;

            owned.plugin = Plugin.manifest.name;
            list = list ++ &[_]user_type.Declared{owned};
        }

        if (user_type.problem(list)) |found| {
            @compileError("plugin " ++ Plugin.manifest.name ++ ": " ++ found);
        }

        const done = list;

        return done;
    }
}

/// Every remote a plugin declares names a plugin it depends on or works with. When that
/// plugin is compiled in too: one it needs must fit, or the build fails; one it only works
/// with that does not fit (or is outside the range) is off, and why.
fn check_remotes(comptime plugins: anytype) []const remote_contract.Off {
    comptime {
        var off: []const remote_contract.Off = &.{};

        for (plugins) |Plugin| {
            for (remotes_of(Plugin)) |Used| {
                const name = remote_name(Used);
                const target = sdk.plugin_of(name);
                const label = "plugin " ++ Plugin.manifest.name ++ ": " ++ name ++ " ";

                const required = declared_in(plugin_define.get(Plugin, "depends_on"), target);
                const optional = declared_in(plugin_define.get(Plugin, "compatible_with"), target);
                const named = if (required != null) required else optional;
                const declared = named orelse @compileError(label ++ "belongs to " ++ target ++
                    ", named in neither `depends_on` nor `compatible_with`");

                for (plugins) |Provider| {
                    if (!std.mem.eql(u8, Provider.manifest.name, target)) {
                        continue;
                    }

                    const others = named_others(Plugin, plugins, target);
                    const why = remote_contract.misfit_among(
                        Used,
                        Provider,
                        declared,
                        others,
                    ) orelse continue;

                    if (required != null) {
                        @compileError(label ++ "does not fit: " ++ why);
                    }

                    off = off ++ &[_]remote_contract.Off{.{
                        .plugin = Plugin.manifest.name,
                        .name = name,
                        .why = why,
                    }};
                }
            }
        }

        return off;
    }
}

/// The compiled-in plugins `Plugin` names besides `target`, with the field groups they
/// register: a remote record of `target`'s may list one placed on its type.
fn named_others(
    comptime Plugin: type,
    comptime plugins: anytype,
    comptime target: []const u8,
) []const remote_contract.Named {
    comptime {
        var others: []const remote_contract.Named = &.{};

        std.debug.assert(target.len > 0);

        for (plugins) |Other| {
            const name = Other.manifest.name;
            // Two steps, not `a orelse b orelse continue`: in comptime a found `a` folds the
            // optional away and the second `orelse` has none to take.
            const depends = plugin_define.get(Plugin, "depends_on");
            const compatible = plugin_define.get(Plugin, "compatible_with");
            const required: ?[]const u8 = declared_in(depends, name);
            const optional: ?[]const u8 = declared_in(compatible, name);
            const named: []const u8 = if (required) |found| found else optional orelse continue;

            if (std.mem.eql(u8, name, target)) {
                continue;
            }

            others = others ++ &[_]remote_contract.Named{.{
                .declared = named,
                .provider = .{
                    .plugin = name,
                    .version = Other.manifest.version,
                    .operations = &.{},
                    .groups = plugin_define.get(Other, "custom_fields"),
                },
            }};
        }

        const done = others;

        return done;
    }
}

/// The text in `list` that names `name` (`shelf`, `shelf@^0.1`), or null.
fn declared_in(comptime list: []const []const u8, comptime name: []const u8) ?[]const u8 {
    comptime {
        std.debug.assert(name.len > 0);

        for (list) |text| {
            if (std.mem.eql(u8, depends_on.parse(text).name, name)) {
                return text;
            }
        }

        return null;
    }
}

/// Whether `Operation` is one the plugin declares.
pub fn owns_operation(comptime Plugin: type, comptime Operation: type) bool {
    comptime std.debug.assert(Plugin.manifest.name.len > 0);

    return own_operation(Plugin, Operation) != null;
}

/// The operation the core runs for `Operation`, one the plugin declares (its
/// `publr.operation.define`, given its words); null when it declares none such.
pub fn own_operation(comptime Plugin: type, comptime Operation: type) ?type {
    comptime {
        std.debug.assert(Plugin.manifest.name.len > 0);

        for (plugin_define.get(Plugin, "operations")) |Declared| {
            const defined = @hasDecl(Declared, "definition") and Declared.definition == Operation;

            if (Declared == Operation or defined) {
                return Declared;
            }
        }

        return null;
    }
}

/// The plugin's name `count` times: the owner of each of its operations or middlewares.
fn owners(comptime Plugin: type, comptime count: u32) []const []const u8 {
    comptime {
        std.debug.assert(Plugin.manifest.name.len > 0);

        var names: []const []const u8 = &.{};

        for (0..count) |_| {
            names = names ++ &[_][]const u8{Plugin.manifest.name};
        }

        return names;
    }
}

pub fn jobs_of(comptime Plugin: type) []const type {
    comptime {
        std.debug.assert(@hasDecl(Plugin, "manifest"));

        if (!plugin_define.has(Plugin, "jobs")) {
            return &.{};
        }

        const list: []const type = plugin_define.get(Plugin, "jobs");

        for (list) |Job| {
            if (!job_define.is_job(Job)) {
                @compileError(Plugin.manifest.name ++ ": `.jobs` lists what `publr.job.define` " ++
                    "makes, not " ++ @typeName(Job));
            }
        }

        return list;
    }
}

/// The webhooks a plugin lists in `.webhooks`, each checked against its declared secrets.
pub fn webhooks_of(comptime Plugin: type) []const type {
    comptime {
        std.debug.assert(@hasDecl(Plugin, "manifest"));

        if (!plugin_define.has(Plugin, "webhooks")) {
            return &.{};
        }

        const list: []const type = plugin_define.get(Plugin, "webhooks");
        const declared = @import("plugin/secret_define.zig").declared_of(Plugin);

        for (list) |Webhook| {
            if (!webhook_define.is_webhook(Webhook)) {
                @compileError(Plugin.manifest.name ++ ": `.webhooks` lists what " ++
                    "`publr.webhook.define` makes, not " ++ @typeName(Webhook));
            }

            for (declared) |secret| {
                if (std.mem.eql(u8, secret.name, Webhook.secret)) {
                    break;
                }
            } else @compileError(Plugin.manifest.name ++ ": webhook " ++ Webhook.name ++
                " is signed with " ++ Webhook.secret ++ ", not a secret in `.secrets`");
        }

        return list;
    }
}

pub fn schema_of(comptime Plugin: type) ?[:0]const u8 {
    comptime {
        std.debug.assert(@hasDecl(Plugin, "manifest"));

        if (!plugin_define.has(Plugin, "schema_sql")) {
            return null;
        }

        const sql: [:0]const u8 = plugin_define.get(Plugin, "schema_sql");

        std.debug.assert(sql.len > 0);

        return sql;
    }
}

/// What a plugin's routes may live under: its name and its namespaces.
fn owned_of(comptime Plugin: type) []const []const u8 {
    comptime {
        var owned: []const []const u8 = &.{Plugin.manifest.name};

        for (plugin_define.get(Plugin, "namespaces")) |namespace| {
            owned = owned ++ &[_][]const u8{namespace.name};
        }

        std.debug.assert(owned.len > 0);

        return owned;
    }
}

pub fn Merged(comptime plugins: anytype) type {
    comptime {
        // Merging checks each plugin's declarations (its providers' and remotes' shapes):
        // the budget grows with what the plugins declare, never fixed.
        const published = @import("published.zig");
        var declared_total: u32 = 0;

        for (plugins) |Plugin| {
            declared_total += published.declared_count(Plugin);
        }

        @setEvalBranchQuota(100_000 + declared_total * published.branches_per_declared);

        var operations: []const type = &.{};
        var namespaces: []const sdk.operation.Namespace = &.{};
        var policies: []const sdk.Policy = &.{};
        var middleware: []const type = &.{};
        var operation_owners: []const []const u8 = &.{};
        var hook_owners: []const []const u8 = &.{};
        var jobs: []const type = &.{};
        var job_owners: []const []const u8 = &.{};
        var webhooks: []const type = &.{};
        var webhook_owners: []const []const u8 = &.{};
        var plugin_grants: []const sdk.PluginGrants = &.{};
        var internal_collections: []const OwnedCollection = &.{};
        var schemas: []const [:0]const u8 = &.{};
        var field_kinds: []const kinds.Kind = &.{};
        var location_rules: []const field_group_model.PluginRule = &.{};
        var columns: []const column_define.Column = &.{};
        var content_types: []const DeclaredType = &.{};
        var taxonomies: []const DeclaredType = &.{};
        var taxonomy_registrations: []const taxonomy_kept.Registered = &.{};
        var custom_fields: []const DeclaredType = &.{};
        var delivery_gates: []const sdk.delivery.Gate = &.{};
        var sign_in_providers: []const SignInProvider = &.{};
        var providers: []const @import("../model/provider.zig").Registered = &.{};
        var user_types: []const user_type.Declared = &.{};
        var routes: []const route.Declared = &.{};
        var row_actions: []const RowAction = &.{};
        var pages: []const OwnedPage = &.{};
        var menu: []const @import("../model/sandboxed_plugin.zig").MenuEntry = &.{};
        var icons: []const @import("../model/sandboxed_plugin.zig").PluginIcon = &.{};
        var panels: []const OwnedPanel = &.{};
        var bars: []const OwnedBar = &.{};
        var registered_statuses: []const @import("../model/flow.zig").Added = &.{};
        var sign_in_at: []const type = &.{};
        var admin_brand: []const type = &.{};
        var app_picker_segment: []const type = &.{};
        var dimension_list: []const dimensions.Native = &.{};
        var request_hooks: []const @import("page_request.zig").Hook = &.{};
        var hosted = false;
        var translations: []const OwnedTranslation = &.{};
        var operator_commands: []const route.DeclaredCommand = &.{};
        var forwards: []const route.DeclaredForward = &.{};
        var before_command: []const type = &.{};
        var serving: []const type = &.{};

        std.debug.assert(plugins.len <= plugins_max);

        depends_on.check(plugins);

        const remotes_off = check_remotes(plugins);

        for (plugins) |Plugin| {
            validate(Plugin);
            const own = plugin_define.get(Plugin, "operations");

            operations = operations ++ own;
            operation_owners = operation_owners ++ owners(Plugin, own.len);
            namespaces = namespaces ++ plugin_define.get(Plugin, "namespaces");
            policies = policies ++ plugin_define.get(Plugin, "policies");
            const listed_hooks = plugin_define.get(Plugin, "middleware");
            const hooks = remote_contract.kept_hooks(Plugin, listed_hooks, remotes_off);

            middleware = middleware ++ hooks;
            hook_owners = hook_owners ++ owners(Plugin, hooks.len);
            // A webhook's delivery runs as one of its plugin's jobs.
            jobs = jobs ++ jobs_of(Plugin) ++ webhooks_of(Plugin);
            job_owners = job_owners ++ owners(Plugin, jobs_of(Plugin).len) ++
                owners(Plugin, webhooks_of(Plugin).len);
            webhooks = webhooks ++ webhooks_of(Plugin);
            webhook_owners = webhook_owners ++ owners(Plugin, webhooks_of(Plugin).len);
            plugin_grants = plugin_grants ++ &[_]sdk.PluginGrants{grants_of(Plugin)};

            for (plugin_define.get(Plugin, "internal_records")) |collection| {
                internal_collections = internal_collections ++ &[_]OwnedCollection{.{
                    .owner = Plugin.manifest.name,
                    .collection = collection,
                }};
            }

            field_kinds = field_kinds ++ field_kinds_of(Plugin);
            location_rules = location_rules ++ location_rule_define.rules_of(Plugin);
            columns = columns ++ column_define.columns_of(Plugin);
            routes = routes ++ route.routes_of(Plugin, owned_of(Plugin));
            row_actions = row_actions ++ admin_slots.row_actions_of(Plugin);

            // Built in, it has no install moment to ask them; checked all the same.
            for (@import("../publr/plugin/onboarding_define.zig").steps_of(Plugin)) |step| {
                if (!owns_operation(Plugin, step.read) or !owns_operation(Plugin, step.save)) {
                    @compileError("plugin " ++ Plugin.manifest.name ++ ": onboarding step \"" ++
                        step.title ++ "\" uses an operation not its own");
                }
            }

            for (admin_slots.pages_of(Plugin)) |page| {
                const used: []const type = if (page.tabs)
                    &.{}
                else if (page.form) |form|
                    &[_]type{ form.read, form.save } ++
                        (if (form.suggest) |Suggest| &[_]type{Suggest} else &[_]type{}) ++
                        (if (form.preview) |Preview| &[_]type{Preview} else &[_]type{})
                else
                    &.{page.operation.?};
                const shown: admin_slots.TopBar = page.top_bar orelse .{};
                const counted: []const type = if (shown.count) |Count| &.{Count} else &.{};

                for (used ++ counted) |Operation| {
                    if (!owns_operation(Plugin, Operation)) {
                        @compileError("plugin " ++ Plugin.manifest.name ++ ": page " ++
                            page.path ++ " uses " ++ Operation.name ++ ", not one of its own");
                    }
                }

                pages = pages ++ &[_]OwnedPage{.{
                    .plugin = Plugin.manifest.name,
                    .page = page,
                    .docs = @import("plugin/manifest.zig").docs_of(Plugin),
                }};
            }

            for (admin_slots.panels_of(Plugin)) |panel| {
                if (!owns_operation(Plugin, panel.operation)) {
                    @compileError("plugin " ++ Plugin.manifest.name ++ ": panel " ++
                        panel.label ++ " is drawn by an operation not its own");
                }

                panels = panels ++ &[_]OwnedPanel{.{
                    .plugin = Plugin.manifest.name,
                    .panel = panel,
                }};
            }

            for (admin_slots.bars_of(Plugin)) |bar| {
                if (!owns_operation(Plugin, bar.operation)) {
                    @compileError("plugin " ++ Plugin.manifest.name ++ ": a bar is drawn " ++
                        "by an operation not its own");
                }

                bars = bars ++ &[_]OwnedBar{.{
                    .plugin = Plugin.manifest.name,
                    .bar = bar,
                }};
            }

            menu = menu ++ @import("plugin/menus.zig").entries_of(Plugin);

            registered_statuses = registered_statuses ++
                @import("plugin/flows.zig").registered_of(Plugin);
            icons = icons ++ @import("plugin/menus.zig").icons_of(Plugin);

            if (plugin_define.has(Plugin, "sign_in_at")) {
                sign_in_at = sign_in_at ++ &[_]type{Plugin};
            }

            if (plugin_define.has(Plugin, "admin_brand")) {
                admin_brand = admin_brand ++ &[_]type{Plugin};
            }

            if (plugin_define.has(Plugin, "app_picker_segment")) {
                app_picker_segment = app_picker_segment ++ &[_]type{Plugin};
            }

            if (plugin_define.has(Plugin, "translations")) {
                for (plugin_define.get(Plugin, "translations")) |translation| {
                    translations = translations ++ &[_]OwnedTranslation{.{
                        .plugin = Plugin.manifest.name,
                        .domain = Plugin.manifest.translates,
                        .translation = translation,
                    }};
                }
            }

            if (@hasField(@TypeOf(Plugin.options), "hooks")) {
                for (Plugin.options.hooks) |Hook| {
                    if (@import("../publr/plugin/hook_define.zig").is_request_hook(Hook)) {
                        request_hooks = request_hooks ++ &[_]@import("page_request.zig").Hook{.{
                            .plugin = Plugin.manifest.name,
                            .run = Hook.wrapped,
                        }};
                    }
                }
            }

            for (dimensions.of(Plugin)) |declared| {
                for (dimension_list) |known| {
                    if (std.mem.eql(u8, known.setting.name, declared.name)) {
                        @compileError("two plugins declare the dimension `" ++ declared.name ++
                            "`");
                    }
                }

                if (dimension_list.len == @import("../model/dimension.zig").dimensions_max) {
                    @compileError("more than 64 dimensions on one site");
                }

                var resolved = declared;

                resolved.list = own_operation(Plugin, declared.list) orelse
                    @compileError("plugin " ++ Plugin.manifest.name ++ ": dimension `" ++
                        declared.name ++ "`'s list is one of its own operations");
                dimension_list = dimension_list ++ &[_]dimensions.Native{.{
                    .setting = dimensions.declared(resolved, Plugin.docs, Plugin.manifest.name),
                    .api = resolved.api,
                }};
            }

            if (plugin_define.has(Plugin, "hosted")) {
                hosted = hosted or plugin_define.get(Plugin, "hosted");
            }

            operator_commands = operator_commands ++ route.operator_commands_of(Plugin);
            forwards = forwards ++ route.forwards_of(Plugin);

            if (plugin_define.has(Plugin, "before_command")) {
                before_command = before_command ++ &[_]type{Plugin};
            }

            if (plugin_define.has(Plugin, "serving")) {
                serving = serving ++ &[_]type{Plugin};
            }
            for (plugin_define.get(Plugin, "content_types")) |def| {
                content_types = content_types ++ &[_]DeclaredType{.{
                    .owner = Plugin.manifest.name,
                    .def = def,
                }};
            }

            for (plugin_define.get(Plugin, "taxonomies")) |def| {
                taxonomies = taxonomies ++ &[_]DeclaredType{.{
                    .owner = Plugin.manifest.name,
                    .def = def,
                }};
            }

            for (plugin_define.get(Plugin, "register_taxonomies")) |entry| {
                taxonomy_registrations = taxonomy_registrations ++ &[_]taxonomy_kept.Registered{.{
                    .plugin = Plugin.manifest.name,
                    .taxonomy = entry.taxonomy,
                    .to = entry.to,
                }};
            }

            for (custom_fields_of(Plugin)) |def| {
                custom_fields = custom_fields ++ &[_]DeclaredType{.{
                    .owner = Plugin.manifest.name,
                    .def = def,
                }};
            }

            if (schema_of(Plugin)) |sql| {
                schemas = schemas ++ &[_][:0]const u8{sql};
            }

            if (plugin_define.has(Plugin, "delivery_gates")) {
                delivery_gates = delivery_gates ++
                    @as([]const sdk.delivery.Gate, plugin_define.get(Plugin, "delivery_gates"));
            }

            providers = providers ++ @import("contract.zig").registered_of(Plugin);
            user_types = user_types ++ user_types_of(Plugin);

            sign_in_providers = sign_in_providers ++
                @import("plugin/sign_in_define.zig").declared_of(Plugin);
        }

        if (user_type.problem(user_types)) |found| {
            @compileError("the plugins' user types: " ++ found);
        }

        if (delivery_gates.len > sdk.delivery.gates_max) {
            @compileError("more delivery gates than a site asks: " ++
                std.fmt.comptimePrint("{d}", .{sdk.delivery.gates_max}));
        }

        if (sign_in_providers.len > sign_in_model.providers_max) {
            @compileError("more sign-in providers than the login page holds: " ++
                std.fmt.comptimePrint("{d}", .{sign_in_model.providers_max}));
        }

        for (sign_in_providers, 0..) |declared, index| {
            for (sign_in_providers[index + 1 ..]) |other| {
                if (sign_in_model.clash(declared, other)) {
                    @compileError("two plugins declare the sign-in provider " ++
                        sign_in_model.path_of(declared));
                }
            }

            const both_read = declared.from_request != null and
                sign_in_model.proxy_of(sign_in_providers[index + 1 ..]) != null;

            if (both_read) {
                @compileError("two sign-in providers read the request; a site has one proxy");
            }
        }

        for (providers, 0..) |declared, index| {
            for (providers[index + 1 ..]) |other| {
                const same = std.mem.eql(u8, declared.contract, other.contract) and
                    std.mem.eql(u8, declared.name, other.name);

                if (same) {
                    @compileError("two providers of " ++ declared.contract ++ " are named " ++
                        declared.name);
                }
            }
        }

        for (plugins, 0..) |Plugin, index| {
            for (plugins, 0..) |Other, other_index| {
                const same_name = std.mem.eql(u8, Plugin.manifest.name, Other.manifest.name);

                if (other_index > index and same_name) {
                    @compileError("two plugins named " ++ Plugin.manifest.name);
                }
            }
        }

        route.assert_distinct(routes);
        route.assert_forwards_distinct(forwards);

        for (content_types, 0..) |declared, index| {
            for (content_types[index + 1 ..]) |other| {
                if (std.mem.eql(u8, declared.def.handle, other.def.handle)) {
                    @compileError("two plugins declare the content type " ++ declared.def.handle);
                }
            }
        }

        for (custom_fields, 0..) |declared, index| {
            for (custom_fields[index + 1 ..]) |other| {
                if (std.mem.eql(u8, declared.def.handle, other.def.handle)) {
                    @compileError("two plugins declare the custom field group " ++
                        declared.def.handle);
                }
            }

            // Another plugin's longer name the group is under makes it that plugin's.
            for (plugins) |Other| {
                const other = Other.manifest.name;
                const claimed = other.len > declared.owner.len and
                    (std.mem.eql(u8, declared.def.handle, other) or
                        (std.mem.startsWith(u8, declared.def.handle, other) and
                            declared.def.handle.len > other.len + 1 and
                            declared.def.handle[other.len] == '_'));

                if (claimed) {
                    @compileError("plugin " ++ declared.owner ++ " can't name a field group " ++
                        declared.def.handle ++ ": the name is under plugin " ++ other ++
                        ", so the group would be " ++ other ++ "'s");
                }
            }
        }

        // A name under a longer plugin's name is that plugin's: `shop` can't name a role
        // `shop_extra_tag` while plugin `shop_extra` is there.
        for (plugins) |Plugin| {
            const owner = Plugin.manifest.name;

            for (@import("plugin/owned_names.zig").of(Plugin)) |named| {
                for (plugins) |Other| {
                    const other = Other.manifest.name;
                    const claimed = other.len > owner.len and
                        owned_name.under(other, named.kind, named.name);

                    if (claimed) {
                        @compileError("plugin " ++ owner ++ " can't name a " ++
                            named.kind.words() ++ " `" ++ named.name ++ "`: the name is " ++
                            "under plugin " ++ other ++ ", so it would be " ++ other ++ "'s");
                    }
                }
            }
        }

        var present: []const @import("published.zig").Interface = &.{};

        for (plugins) |Plugin| {
            present = present ++ &[_]@import("published.zig").Interface{
                @import("published.zig").of(Plugin),
            };
        }

        for (plugins) |Plugin| {
            @import("published.zig").check(Plugin, present);
        }

        return struct {
            pub const all = plugins;
            pub const merged_operations = operations;
            pub const merged_namespaces = namespaces;
            pub const merged_policies = policies;
            pub const merged_hooks = middleware;
            pub const merged_operation_owners = operation_owners;
            pub const merged_hook_owners = hook_owners;
            /// The remotes another compiled-in plugin switches off, and why.
            pub const merged_remotes_off = remotes_off;
            pub const merged_jobs = jobs;
            pub const merged_job_owners = job_owners;
            /// The webhooks compiled-in plugins declare, and the plugin of each.
            pub const merged_webhooks = webhooks;
            pub const merged_webhook_owners = webhook_owners;
            pub const merged_plugin_grants = plugin_grants;
            pub const merged_internal_collections = internal_collections;
            pub const merged_schemas = schemas;
            pub const merged_field_kinds = field_kinds;
            pub const merged_location_rules = location_rules;
            pub const merged_columns = columns;
            pub const merged_content_types = content_types;
            /// The taxonomies compiled-in plugins declare, each with its owner.
            pub const merged_taxonomies = taxonomies;
            /// The taxonomies compiled-in plugins put on other plugins' types.
            pub const merged_taxonomy_registrations = taxonomy_registrations;
            pub const merged_custom_fields = custom_fields;
            pub const merged_delivery_gates = delivery_gates;
            pub const merged_sign_in_providers = sign_in_providers;
            /// Every provider the plugins register into a contract, in plugin order.
            pub const merged_providers = providers;
            /// Every type of user the plugins register, in plugin order.
            pub const merged_user_types = user_types;
            pub const merged_routes = routes;
            /// Every plugin's actions on other pages' rows, in name order.
            pub const merged_row_actions = row_actions;
            /// Every plugin's own pages, in name order.
            pub const merged_pages = pages;
            /// Every plugin's top bar entries, in name order.
            /// Every plugin's menu items, in name order.
            pub const merged_menu = menu;
            /// Every plugin's own icons, in name order.
            pub const merged_icons = icons;
            /// Every plugin's edit-form panels, in name order.
            pub const merged_panels = panels;
            /// Every plugin's bars over the admin and over records' forms, in name order.
            pub const merged_bars = bars;
            /// Statuses plugins add to other plugins' flows, in name order.
            pub const merged_registered_statuses = registered_statuses;
            /// The plugins that may send someone who must sign in elsewhere, in name order.
            pub const merged_sign_in_at = sign_in_at;
            /// The plugins that say whose admin it is, in name order; the first that names
            /// one wins.
            pub const merged_admin_brand = admin_brand;
            /// The plugins that join a segment to the app picker, in name order.
            pub const merged_app_picker_segment = app_picker_segment;
            /// Every PO file the plugins bring, in plugin order.
            pub const merged_translations = translations;
            /// The dimensions the plugins declare, in plugin order.
            pub const merged_dimensions = dimension_list;
            /// Every `publr.hook.request`, in plugin order.
            pub const merged_request_hooks = request_hooks;
            /// A plugin says the project runs on a host (`pub const hosted = true`): its
            /// folder and binary are never on the machine of the person in its admin.
            pub const merged_hosted = hosted;
            /// The plugins that keep a `State`, in name order.
            pub const merged_stateful = state.stateful(plugins);
            pub const merged_operator_commands = operator_commands;
            /// The path prefixes plugins hand to other servers on this machine, in name order.
            pub const merged_forwards = forwards;
            /// The plugins with a CLI pre-command hook, in name order.
            pub const merged_before_command = before_command;
            /// The plugins with a hook for when `serve` listens, in name order.
            pub const merged_serving = serving;
        };
    }
}

pub const testing = struct {
    pub const Hello = plugin_define.Bind(hello, plugin_define.Words(.{
        .{ "main", "Test plugin: records greetings as records of its own type\n\n" ++
            "A test namespace with one operation." },
        .{ @typeName(hello.Greeting), "Greeting\n\nA greeting." },
        .{ @typeName(hello.Greeting) ++ ".note", "Note" },
        .{ @typeName([]const u8), "Mood\n\nHow the greeter felt" },
        .{
            "operation:record",
            "Record a greeting\n\nExample:\n  in: { \"note\": \"hi\" }\n  out: { \"rows\": 1 }",
        },
        .{ @typeName(hello.RecordIn) ++ ".note", "What the greeting says" },
        .{ @typeName(hello.RecordOut) ++ ".rows", "How many greetings there are now" },
    }));

    const hello = struct {
        const record_define = @import("../publr/plugin/record_define.zig");
        const field_kind_define = @import("../publr/plugin/field_kind_define.zig");
        const host_module = @import("../publr/extend/host.zig");

        pub const plugin = plugin_define.define(.{
            .name = "hello",
            .version = "0.1.0",
        }, .{
            .records = .{Greetings},
            .field_kinds = .{Mood},
            .operations = .{Record},
            .hooks = .{hook_define.after(Record, counted)},
            .roles = roles,
            .extend = extend,
        });

        pub const Greeting = struct {
            note: []const u8,
        };
        const Greetings = record_define.define(Greeting, .{
            .name = "hello.greeting",
            .title_field = .note,
        });
        const Mood = field_kind_define.kind([]const u8, .{
            .name = "mood",
            .icon = "user",
        });

        fn extend(host: *host_module.Host) public_operation.Error!void {
            std.debug.assert(host.routes.len == 0);

            try host.bootstrap(started);
            try host.policy(&no_shouting);
            try host.route(.{
                .path = "/api/hello/greeting",
                .handler = &greeting,
            });
            try host.route(.{
                .method = .post,
                .path = "/api/hello/greeting",
                .handler = &greeting,
            });
            try host.route(.{
                .method = .post,
                .path = "/api/hello/upload",
                .stream = &counted_upload,
            });
        }

        /// Run once the database opens: a plugin declares it with the public error set.
        fn started(ctx: *PluginCtx) public_operation.Error!void {
            std.debug.assert(ctx.now().ms >= 0);
        }

        /// An upload taken a piece at a time, answered with how many bytes came.
        const counted_upload: route.Stream = .{
            .bytes_max = 1 << 20,
            .open = &upload_open,
            .write = &upload_write,
            .finish = &upload_finish,
            .abort = &upload_abort,
        };

        fn upload_open(
            request: *route.Request,
            _: *route.Response,
            _: *route.Context,
        ) anyerror!?*anyopaque {
            std.debug.assert(request.method() == .POST);

            const received = try std.heap.page_allocator.create(u64);

            received.* = 0;

            return received;
        }

        fn upload_write(upload: *anyopaque, bytes: []const u8) anyerror!void {
            const received: *u64 = @ptrCast(@alignCast(upload));

            std.debug.assert(bytes.len > 0);

            received.* += bytes.len;
        }

        fn upload_finish(
            upload: *anyopaque,
            response: *route.Response,
            _: *route.Context,
        ) anyerror!void {
            const received: *u64 = @ptrCast(@alignCast(upload));
            defer std.heap.page_allocator.destroy(received);

            std.debug.assert(received.* <= counted_upload.bytes_max);

            try response.json(.created, .{
                .bytes = received.*,
            });
        }

        fn upload_abort(upload: *anyopaque) void {
            const received: *u64 = @ptrCast(@alignCast(upload));

            std.debug.assert(received.* <= counted_upload.bytes_max);
            std.heap.page_allocator.destroy(received);
        }

        /// Who is asking, as the route sees them.
        fn greeting(
            request: *route.Request,
            response: *route.Response,
            ctx: *route.Context,
        ) route.Error!void {
            const found = try ctx.caller(request, response) orelse return;
            const view = found.caller();

            std.debug.assert(request.path().len > 0);

            try response.json(.ok, .{
                .caller = if (view.signed_in()) "user" else "anonymous",
            });
        }
        const roles = [_]Role{
            .{
                .name = "hello_writer",
                .label = "Writer",
            },
            .{
                .name = "hello_greeter",
                .label = "Greeter",
            },
        };

        pub const RecordIn = struct {
            note: []const u8,
        };
        pub const RecordOut = struct {
            rows: u32,
        };
        pub const Record = operation_define.define(RecordIn, RecordOut, .{
            .name = "record",
            .kind = .write,
            .run = record_greeting,
        });

        const record_greeting = struct {
            fn run(ctx: *PluginCtx, in: RecordIn) public_operation.Error!RecordOut {
                std.debug.assert(in.note.len > 0);
                std.debug.assert(ctx.now().ms >= 0);

                const record = @import("../operations/record.zig");
                const document = try Json.document(ctx.arena(), .{
                    .note = in.note,
                });

                _ = try ctx.call(record.Create, .{
                    .type = "hello.greeting",
                    .document = document,
                });

                const all = try ctx.call(record.List, .{
                    .type = "hello.greeting",
                    .limit = 200,
                });

                return .{
                    .rows = @intCast(all.records.len),
                };
            }
        }.run;

        fn counted(
            ctx: *PluginCtx,
            in: *Record.In,
            out: *const Record.Out,
        ) public_operation.Error!void {
            std.debug.assert(in.note.len > 0);
            std.debug.assert(out.rows > 0);
            ctx.emit(Recorded, .{
                .note = in.note,
            });
        }

        pub const Recorded = hook_define.event(.{
            .name = "recorded",
            .payload = struct {
                note: []const u8,
            },
        });

        const policy = @import("../publr/extend/policy.zig");

        fn no_shouting(_: policy.View, request: policy.Request) policy.Grant {
            std.debug.assert(request.operation_name.len > 0);

            return .{};
        }
    };
};

test "the test plugin passes the contract and merges into a registry" {
    const Bundle = Merged(.{testing.Hello});
    const TestSDK = sdk.SDK(.{
        .operations = Bundle.merged_operations,
        .namespaces = Bundle.merged_namespaces,
        .policies = Bundle.merged_policies,
        .hooks = Bundle.merged_hooks,
        .schemas = Bundle.merged_schemas,
    });

    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    try TestSDK.apply_schemas(&harness.fixture.connection);

    var system = harness.ctx(.system);
    try plugin_types.apply(&system, Bundle.merged_content_types);
    try sdk.stored_roles.declare(&system, "hello", comptime roles_of(testing.Hello));
    // What each role may call, granted as an administrator would.
    try @import("../store.zig").role_grants.add(system.db, "editor", &.{"hello.*"});
    try @import("../store.zig").role_grants.add(system.db, "hello_greeter", &.{"hello.record"});

    var ctx = harness.ctx(.{
        .user = .{
            .id = "u_1",
            .roles = &.{"editor"},
        },
    });
    const first = try TestSDK.dispatch(&ctx, testing.Hello.source.Record, .{
        .note = "hi",
    });
    const second = try TestSDK.dispatch(&ctx, testing.Hello.source.Record, .{
        .note = "again",
    });

    try std.testing.expectEqual(@as(u32, 1), first.rows);
    try std.testing.expectEqual(@as(u32, 2), second.rows);

    // A plugin's role reaches what it was granted; an account holding no role, nothing.
    var greeter = harness.ctx(.{
        .user = .{
            .id = "u_2",
            .roles = &.{"hello_greeter"},
        },
    });
    var nobody = harness.ctx(.{
        .user = .{
            .id = "u_3",
            .roles = &.{},
        },
    });
    try std.testing.expect(TestSDK.may(&greeter, testing.Hello.source.Record));
    try std.testing.expect(!TestSDK.may(&nobody, testing.Hello.source.Record));
    const Record = testing.Hello.source.Record;

    try std.testing.expectError(error.Denied, TestSDK.dispatch(&nobody, Record, .{
        .note = "no",
    }));
    try std.testing.expect(TestSDK.namespace_of("hello") != null);
    try std.testing.expectEqual(@as(usize, 1), Bundle.merged_policies.len);
    try std.testing.expectEqual(@as(usize, 1), Bundle.merged_field_kinds.len);
    try std.testing.expectEqualStrings("hello.mood", Bundle.merged_field_kinds[0].id);
}

test {
    _ = job_define;
    _ = @import("plugin/manifest.zig");
    _ = @import("plugin/access_define.zig");
    _ = @import("plugin/wire.zig");
    _ = runtime;
    _ = @import("plugin/remote_fields.zig");
    _ = @import("plugin/remote_contract.zig");
    _ = @import("plugin/admin_described.zig");
    _ = @import("plugin/doc_imports.zig");
    _ = @import("plugin/view_wire.zig");
    _ = @import("plugin/owned_names.zig");
    _ = @import("../publr/extend/host.zig");
}

/// A plugin that emits its own event: an `after` hook keeps it inside the write and refuses
/// "nobody"; an `on` hook hears it from the queue.
const Teller = plugin_define.Bind(teller, plugin_define.Words(.{
    .{ "main", "Test plugin: tells and hears" },
    .{
        "operation:tell",
        "Tell someone\n\nExample:\n  in: { \"who\": \"ada\" }\n  out: { \"told\": \"ada\" }",
    },
    .{ @typeName(teller.TellIn) ++ ".who", "Whom to tell" },
    .{ @typeName(teller.TellOut) ++ ".told", "Whom it told" },
}));

const teller = struct {
    pub const plugin = plugin_define.define(.{
        .name = "teller",
        .version = "0.1.0",
    }, .{
        .operations = .{Tell},
        .events = .{Told},
        .hooks = .{
            hook_define.after(Told, kept),
            hook_define.on(Told, heard),
            hook_define.on(Tell, answered),
        },
    });

    pub const Told = hook_define.event(.{
        .name = "told",
        .payload = struct {
            who: []const u8,
        },
    });

    pub const TellIn = struct {
        who: []const u8,
    };
    pub const TellOut = struct {
        told: []const u8,
    };
    pub const Tell = operation_define.define(TellIn, TellOut, .{
        .name = "tell",
        .kind = .write,
        .run = tell,
    });

    fn tell(ctx: *PluginCtx, in: TellIn) public_operation.Error!TellOut {
        std.debug.assert(in.who.len > 0);

        ctx.emit(Told, .{
            .who = in.who,
        });

        return .{
            .told = in.who,
        };
    }

    fn kept(ctx: *PluginCtx, told: Told.Payload) public_operation.Error!void {
        std.debug.assert(host_of(ctx).inner.db.transaction_depth >= 1);

        if (std.mem.eql(u8, told.who, "nobody")) {
            return error.Conflict;
        }

        try line(ctx, "kept", told.who);
    }

    fn heard(ctx: *QueueCtx, told: Told.Payload) public_operation.Error!void {
        std.debug.assert(host_of(ctx.base).inner.db.transaction_depth == 0);

        try line(ctx.base, "heard", told.who);
    }

    fn answered(ctx: *QueueCtx, out: Tell.Out) public_operation.Error!void {
        std.debug.assert(host_of(ctx.base).inner.db.transaction_depth == 0);

        try line(ctx.base, "answered", out.told);
    }

    const QueueCtx = @import("plugin/queue.zig").QueueCtx;

    fn line(
        ctx: *PluginCtx,
        comptime what: []const u8,
        who: []const u8,
    ) public_operation.Error!void {
        std.debug.assert(who.len > 0);

        const told = @import("../publr/extend/powers.zig").database(ctx);

        try told.exec("INSERT INTO told (what, who) VALUES (?1, ?2)", .{ what, who });
    }
};

test "a plugin's event: after hooks in the write, on hooks from the queue, a refusal rolls back" {
    const Bundle = Merged(.{Teller});
    const TestSDK = sdk.SDK(.{
        .operations = Bundle.merged_operations,
        .hooks = Bundle.merged_hooks,
        .operation_owners = Bundle.merged_operation_owners,
        .hook_owners = Bundle.merged_hook_owners,
    });

    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var ctx = harness.ctx(.system);
    try ctx.db.exec("CREATE TABLE told (what TEXT NOT NULL, who TEXT NOT NULL)");

    _ = try TestSDK.dispatch(&ctx, teller.Tell, .{
        .who = "ada",
    });

    // The `after` hook ran in the write; nothing heard from the queue yet.
    try std.testing.expectEqual(@as(u32, 1), try sdk.testing.count(&ctx, "told"));
    try std.testing.expectEqual(@as(u32, 2), try sdk.testing.count(&ctx, "job_queue"));

    // Refused by the `after` hook: the write and its events are gone.
    try std.testing.expectError(error.Conflict, TestSDK.dispatch(&ctx, teller.Tell, .{
        .who = "nobody",
    }));
    try std.testing.expectEqual(@as(u32, 1), try sdk.testing.count(&ctx, "told"));
    try std.testing.expectEqual(@as(u32, 2), try sdk.testing.count(&ctx, "job_queue"));

    var worker = harness.ctx(.system);
    try std.testing.expectEqual(@as(u32, 2), try TestSDK.jobs.drain(&worker, 8));

    var select = try ctx.db.prepare("SELECT what, who FROM told ORDER BY rowid");
    defer select.finalize();

    const Row = struct {
        what: []const u8,
        who: []const u8,
    };
    const expected = [_][2][]const u8{
        .{ "kept", "ada" },
        .{ "heard", "ada" },
        .{ "answered", "ada" },
    };

    for (expected) |pair| {
        try std.testing.expect(try select.step());

        const row = try select.read(Row, harness.fixed.allocator());

        try std.testing.expectEqualStrings(pair[0], row.what);
        try std.testing.expectEqualStrings(pair[1], row.who);
    }

    try std.testing.expect(!try select.step());
}

const AdjustIn = struct {
    sku: []const u8,
    delta: i64,
    note: ?[]const u8 = null,
};

const AdjustOut = struct {
    total: i64,
    sku: []const u8,
};

test "a remote operation that fits the compiled-in one it names; the manifest carries both" {
    const Provider = plugin_define.Bind(struct {
        pub const plugin = plugin_define.define(.{
            .name = "provider",
            .version = "1.2.0",
        }, .{
            .operations = .{Adjust},
        });
        pub const Adjust = operation_define.define(AdjustIn, AdjustOut, .{
            .name = "adjust",
            .kind = .write,
            .run = adjust,
        });

        fn adjust(_: *PluginCtx, in: AdjustIn) public_operation.Error!AdjustOut {
            return .{
                .total = in.delta,
                .sku = in.sku,
            };
        }
    }, plugin_define.Words(.{
        .{ "main", "Provides an operation\n\nOne operation." },
        .{
            "operation:adjust",
            "Adjust a count\n\nExample:\n  in: { \"sku\": \"a\", \"delta\": 1 }\n" ++
                "  out: { \"total\": 1, \"sku\": \"a\" }",
        },
        .{ @typeName(AdjustIn) ++ ".sku", "The thing counted" },
        .{ @typeName(AdjustIn) ++ ".delta", "By how much" },
        .{ @typeName(AdjustIn) ++ ".note", "Why" },
        .{ @typeName(AdjustOut) ++ ".total", "The count now" },
        .{ @typeName(AdjustOut) ++ ".sku", "The thing counted" },
    }));
    const User = plugin_define.Bind(struct {
        pub const plugin = plugin_define.define(.{
            .name = "user_side",
            .version = "0.1.0",
        }, .{
            .compatible_with = .{"provider@^1.0"},
            .remotes = .{Adjust},
        });
        pub const Adjust = @import("../publr/plugin/hook_define.zig").remote.operation(
            "provider.adjust",
            struct {
                sku: []const u8,
                delta: i64,
            },
            struct {
                total: i64,
            },
        );
    }, plugin_define.Words(.{
        .{ "main", "Uses the provider" },
    }));
    const Bundle = Merged(.{ Provider, User });

    try std.testing.expectEqual(@as(usize, 1), Bundle.merged_operations.len);
    try std.testing.expectEqual(@as(usize, 1), comptime remotes_of(User).len);

    const written = comptime @import("plugin/manifest.zig").of(User);

    try std.testing.expectEqualStrings("provider.adjust", written.remotes[0].name);
    try std.testing.expectEqualStrings("provider@^1.0", written.compatible_with[0]);
    try std.testing.expectEqual(@as(usize, 3), written.remotes[0].input.len);
}
