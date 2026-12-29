const std = @import("std");
const builtin = @import("builtin");
const plugin_define = @import("../sdk/plugin/bound.zig");
const sdk = @import("../sdk.zig");
const db = @import("../lib/db.zig");
const contract = @import("../sdk/plugin.zig");
const status_registry = @import("../model/status.zig");
const kind_registry = @import("../model/kinds.zig");
const filter_registry = @import("../model/filter.zig");
const role_registry = @import("../model/role.zig");
const heartbeat = @import("../operations/heartbeat.zig");
const money_operations = @import("../operations/money.zig");
const ledger_operations = @import("../operations/ledger.zig");
const project = @import("../operations/project.zig");
const custom_fields = @import("../operations/custom_fields.zig");
const user = @import("../operations/user.zig");
const sign_in = @import("../operations/sign_in.zig");
const sign_on = @import("../operations/sign_on.zig");
const device = @import("../operations/device.zig");
const apps = @import("../operations/apps.zig");
const preset_operations = @import("../operations/preset.zig");
const removal = @import("../operations/removal.zig");
const approval_operations = @import("../operations/approval.zig");
const trash = @import("../operations/trash.zig");
const identity = @import("../operations/identity.zig");
const status = @import("../operations/status.zig");
const flow_operations = @import("../operations/flow.zig");
const job = @import("../operations/job.zig");
const clock = @import("../operations/clock.zig");
const random_operations = @import("../operations/random.zig");
const webhook = @import("../operations/webhook.zig");
const work = @import("../operations/work.zig");
const notification = @import("../operations/notification.zig");
const role = @import("../operations/role.zig");
const access_operations = @import("../operations/access.zig");
const content_type = @import("../operations/content_type.zig");
const settings_operations = @import("../operations/settings.zig");
const record = @import("../operations/record.zig");
const taxonomy = @import("../operations/taxonomy.zig");
const term = @import("../operations/term.zig");
const media = @import("../operations/media.zig");
const snapshot = @import("../operations/snapshot.zig");
const view = @import("../operations/view.zig");
const rail = @import("../operations/rail.zig");
const internal = @import("../operations/internal.zig");
const plugin_operations = @import("../operations/plugin.zig");
const plugin_lifecycle = @import("../operations/plugin/lifecycle.zig");
const plugin_types = @import("../sdk/plugin/types.zig");
const plugin_contracts = @import("../model/plugin_contracts.zig");
const remote_contract = @import("../sdk/plugin/remote_contract.zig");
const shapes = @import("../model/contract.zig");
const activity = @import("../operations/activity.zig");
const errors = @import("../operations/errors.zig");
const ai = @import("../operations/ai.zig");
const secret = @import("../operations/secret.zig");
const encryption = @import("../operations/encryption.zig");
const vault_people = @import("../operations/vault_people.zig");
const connection_operations = @import("../operations/connection.zig");
const http_operations = @import("../operations/http.zig");
const mail_operations = @import("../operations/mail.zig");
const update = @import("../operations/update.zig");
const design_operations = @import("../operations/design.zig");
const health = @import("../operations/health.zig");
const operation_operations = @import("../operations/operation.zig");
const event_operations = @import("../operations/event.zig");
const mod_operations = @import("../operations/mod.zig");
const provider_operations = @import("../operations/provider.zig");
const site_script_operations = @import("../operations/site_script.zig");
const user_type_operations = @import("../operations/user_type.zig");
const link_operations = @import("../operations/link.zig");
const messaging_operations = @import("../operations/messaging.zig");
const request_operations = @import("../operations/request.zig");
const branch_operations = @import("../operations/branch.zig");
const merge_operations = @import("../operations/merge.zig");
const merge = @import("merge.zig");
const branches = @import("branches.zig");
const messaging = @import("../sdk/messaging.zig");

/// A plugin's `components/<name>.publr`, which an app imports as `plugin:<plugin>/<name>`:
/// compiled in, or carried by an installed plugin's module.
pub const PluginComponent = sdk.sandboxed_plugins.Component;

/// Every compiled-in plugin's components; none in a build listing none.
pub const plugin_components: []const PluginComponent = listed: {
    const listed = @import("native_plugins");

    if (!@hasDecl(listed, "components")) {
        break :listed &.{};
    }

    var out: [listed.components.len]PluginComponent = undefined;

    for (listed.components, &out) |component, *slot| {
        slot.* = .{
            .plugin = component.plugin,
            .name = component.name,
            .text = component.text,
        };
    }

    const done = out;

    break :listed &done;
};

/// Every compiled-in plugin's interactive components, built as an installed plugin's are.
pub const plugin_interactive: []const sdk.sandboxed_plugins.Interactive = listed: {
    const listed = @import("native_interactive");
    var out: [listed.all.len]sdk.sandboxed_plugins.Interactive = undefined;

    for (listed.all, &out) |carried, *slot| {
        slot.* = .{
            .plugin = carried.plugin,
            .components = carried.components,
            .render = carried.render,
            .browser = carried.browser,
            .classes = carried.classes,
        };
    }

    const done = out;

    break :listed &done;
};

/// The compiled-in plugins, each bound to its doc comments.
pub const bound_plugins = bound: {
    const listed = @import("native_plugins");
    var types: [listed.all.len]type = undefined;

    for (listed.all, listed.docs, &types) |Module, Docs, *slot| {
        slot.* = plugin_define.Bind(Module, Docs);
    }

    break :bound types;
};

pub const native_plugins = contract.Merged(bound_plugins);

/// The compiled-in plugins lists of plugins show: translation plugins are listed apart.
pub const listed_native = listed: {
    var kept: []const type = &.{};

    for (bound_plugins) |Plugin| {
        if (Plugin.manifest.translates.len == 0) {
            kept = kept ++ &[_]type{Plugin};
        }
    }

    const done = kept[0..kept.len].*;

    break :listed done;
};

/// The compiled-in translation plugins.
pub const native_translations = listed: {
    var kept: []const type = &.{};

    for (bound_plugins) |Plugin| {
        if (Plugin.manifest.translates.len > 0) {
            kept = kept ++ &[_]type{Plugin};
        }
    }

    const done = kept[0..kept.len].*;

    break :listed done;
};

/// What each compiled-in plugin reads of visitors' requests (`.request`), when it says.
pub const request_reads: []const RequestDeclaration = reads: {
    @setEvalBranchQuota(1000 + bound_plugins.len * 256);

    var list: []const RequestDeclaration = &.{};

    for (bound_plugins) |Plugin| {
        const reads = @import("../sdk/plugin/manifest.zig").request_of(Plugin);

        if (reads.any()) {
            list = list ++ &[_]RequestDeclaration{.{
                .plugin = Plugin.manifest.name,
                .reads = reads,
            }};
        }
    }

    const done = list;

    break :reads done;
};

/// The scripts each compiled-in plugin may put on pages (`.site_scripts`).
pub const site_scripts: []const ScriptDeclaration = scripts: {
    @setEvalBranchQuota(1000 + bound_plugins.len * 256);

    var list: []const ScriptDeclaration = &.{};

    for (bound_plugins) |Plugin| {
        const declared = @import("../sdk/plugin/manifest.zig").site_scripts_of(Plugin);

        if (declared.len > 0) {
            list = list ++ &[_]ScriptDeclaration{.{
                .plugin = Plugin.manifest.name,
                .scripts = declared,
            }};
        }
    }

    const done = list;

    break :scripts done;
};

pub const ScriptDeclaration = struct {
    plugin: []const u8,
    scripts: []const @import("../model/site_script.zig").SiteScript,
};

pub const RequestDeclaration = struct {
    plugin: []const u8,
    reads: @import("../model/sandboxed_plugin.zig").RequestReads,
};

/// The compiled-in plugins' remotes another compiled-in plugin switches off, and why: off
/// from the start, their hooks left out of the build.
pub const remotes_off = native_plugins.merged_remotes_off;

const core_operations = heartbeat.operations ++ project.operations ++ custom_fields.operations ++
    user.operations ++
    sign_in.operations ++ sign_on.operations ++ device.operations ++ identity.operations ++
    status.operations ++ flow_operations.operations ++ job.operations ++ clock.operations ++
    random_operations.operations ++
    webhook.operations ++
    work.operations ++
    notification.operations ++
    role.operations ++
    access_operations.operations ++
    content_type.operations ++
    settings_operations.operations ++
    record.operations ++ taxonomy.operations ++ term.operations ++ media.operations ++
    snapshot.operations ++
    view.operations ++ rail.operations ++ plugin_operations.operations ++ internal.operations ++
    activity.operations ++ errors.operations ++ apps.operations ++ preset_operations.operations ++
    ai.operations ++
    secret.operations ++ encryption.operations ++ vault_people.operations ++
    connection_operations.operations ++
    http_operations.operations ++
    mail_operations.operations ++
    update.operations ++
    removal.operations ++ approval_operations.operations ++ trash.operations ++
    design_operations.operations ++
    health.operations ++ operation_operations.operations ++ event_operations.operations ++
    mod_operations.operations ++
    provider_operations.operations ++ money_operations.operations ++ ledger_operations.operations ++
    user_type_operations.operations ++ link_operations.operations ++
    messaging_operations.operations ++ request_operations.operations ++
    branch_operations.operations ++ merge_operations.operations ++
    site_script_operations.operations;
const core_namespaces = [_]sdk.operation.Namespace{
    branch_operations.namespace,
    merge_operations.namespace,
    heartbeat.namespace,
    project.namespace,
    custom_fields.namespace,
    user.namespace,
    sign_on.namespace,
    device.namespace,
    identity.namespace,
    status.namespace,
    flow_operations.namespace,
    job.namespace,
    webhook.namespace,
    work.namespace,
    notification.namespace,
    operation_operations.namespace,
    event_operations.namespace,
    mod_operations.namespace,
    role.namespace,
    access_operations.namespace,
    content_type.namespace,
    settings_operations.namespace,
    record.namespace,
    taxonomy.namespace,
    term.namespace,
    media.namespace,
    snapshot.namespace,
    view.namespace,
    rail.namespace,
    plugin_operations.namespace,
    internal.namespace,
    activity.namespace,
    errors.namespace,
    apps.namespace,
    preset_operations.namespace,
    ai.namespace,
    secret.namespace,
    encryption.namespace,
    vault_people.namespace,
    connection_operations.namespace,
    http_operations.namespace,
    mail_operations.namespace,
    update.namespace,
    removal.namespace,
    approval_operations.namespace,
    trash.namespace,
    design_operations.namespace,
    health.namespace,
    provider_operations.namespace,
    site_script_operations.namespace,
    money_operations.namespace,
    ledger_operations.namespace,
    user_type_operations.namespace,
    link_operations.namespace,
    messaging_operations.namespace,
    request_operations.namespace,
};

/// The names no plugin may take: every core namespace, `app` (what an app's users call is
/// `app.<plugin>.<verb>`) and `settings`.
pub const reserved_names = [_][]const u8{ "app", "settings", role_registry.owner_core } ++
    core_namespace_names;

const core_namespace_names = names: {
    var names: [core_namespaces.len][]const u8 = undefined;

    for (core_namespaces, &names) |namespace, *name| {
        name.* = namespace.name;
    }

    break :names names;
};

/// Whether `operation_name` is core's, not a plugin's.
pub fn is_core_operation(operation_name: []const u8) bool {
    std.debug.assert(operation_name.len > 0);
    std.debug.assert(core_namespace_names.len > 0);

    const namespace = sdk.operation.namespace(operation_name);

    for (core_namespace_names) |name| {
        if (std.mem.eql(u8, name, namespace)) {
            return true;
        }
    }

    return false;
}

comptime {
    // Each name against each plugin's, a byte at a time.
    @setEvalBranchQuota(1000 + bound_plugins.len * reserved_names.len * contract.name_len_max);

    for (bound_plugins) |Plugin| {
        for (reserved_names) |reserved| {
            if (std.mem.eql(u8, Plugin.manifest.name, reserved)) {
                @compileError("plugin " ++ reserved ++ ": the name is core's");
            }
        }
    }
}

/// The internal record collection `kind` of plugin `plugin`, compiled in or installed, if
/// it declared one.
pub fn internal_collection(
    ctx: *const sdk.Ctx,
    plugin: []const u8,
    kind: []const u8,
) ?contract.InternalCollection {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(kind.len > 0);

    for (native_plugins.merged_internal_collections) |owned| {
        const named = std.mem.eql(u8, owned.collection.kind, kind);

        if (named and std.mem.eql(u8, owned.owner, plugin)) {
            return owned.collection;
        }
    }

    const sandboxed = ctx.sandboxed_plugins orelse return null;

    for (sandboxed.manifests()) |manifest| {
        if (std.mem.eql(u8, manifest.name, plugin)) {
            return @import("../model/internal_record.zig").find(manifest.internal_records, kind);
        }
    }

    return null;
}

const model_ledger = @import("../model/ledger.zig");

/// A plugin's ledger, as it declares it (`publr.ledger.define`).
pub const OwnedLedger = struct {
    owner: []const u8,
    declaration: model_ledger.Declaration,
};

/// Every compiled-in plugin's ledger.
pub const native_ledgers: []const OwnedLedger = ledgers: {
    const ledger_define = @import("../publr/plugin/ledger_define.zig");
    var list: []const OwnedLedger = &.{};

    for (bound_plugins) |Plugin| {
        if (ledger_define.declared_of(Plugin)) |declaration| {
            list = list ++ &[_]OwnedLedger{.{
                .owner = Plugin.manifest.name,
                .declaration = declaration,
            }};
        }
    }

    const done = list;

    break :ledgers done;
};

/// Plugin `plugin`'s ledger, compiled in or installed; null when it declares none.
pub fn ledger_of(ctx: *const sdk.Ctx, plugin: []const u8) ?model_ledger.Declaration {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    for (native_ledgers) |owned| {
        if (std.mem.eql(u8, owned.owner, plugin)) {
            return owned.declaration;
        }
    }

    const sandboxed = ctx.sandboxed_plugins orelse return null;

    for (sandboxed.manifests()) |manifest| {
        if (std.mem.eql(u8, manifest.name, plugin)) {
            return manifest.ledger;
        }
    }

    return null;
}

/// Every plugin's ledger, compiled in and installed.
pub fn ledgers(
    ctx: *const sdk.Ctx,
    arena: std.mem.Allocator,
) error{OutOfMemory}![]const OwnedLedger {
    var all: std.ArrayList(OwnedLedger) = .empty;

    try all.appendSlice(arena, native_ledgers);

    const sandboxed = ctx.sandboxed_plugins orelse return all.items;

    for (sandboxed.manifests()) |manifest| {
        if (manifest.ledger) |declaration| {
            try all.append(arena, .{
                .owner = manifest.name,
                .declaration = declaration,
            });
        }
    }

    std.debug.assert(all.items.len >= native_ledgers.len);

    return all.items;
}

/// Every internal record collection, compiled in and installed, with the plugin keeping it.
pub fn internal_collections(
    ctx: *const sdk.Ctx,
    arena: std.mem.Allocator,
) error{OutOfMemory}![]const contract.OwnedCollection {
    var all: std.ArrayList(contract.OwnedCollection) = .empty;

    try all.appendSlice(arena, native_plugins.merged_internal_collections);

    const sandboxed = ctx.sandboxed_plugins orelse return all.items;

    for (sandboxed.manifests()) |manifest| {
        for (manifest.internal_records) |collection| {
            try all.append(arena, .{
                .owner = manifest.name,
                .collection = collection,
            });
        }
    }

    return all.items;
}

/// An operation's shapes as declarations of their own, so each is described on its own when
/// the binary compiles, whatever else is.
fn Shapes(comptime Operation: type) type {
    return struct {
        pub const input = shapes.describe(Operation.In);
        pub const output = shapes.describe(Operation.Out);
    };
}

/// The compiled-in plugins as providers: each operation's shapes, for the contracts of the
/// installed plugins that use them. Each shape is described when the binary compiles, one
/// operation at a time.
pub fn native_providers(
    arena: std.mem.Allocator,
) error{OutOfMemory}![]const plugin_contracts.Provider {
    const plugins = bound_plugins;
    const list = try arena.alloc(plugin_contracts.Provider, plugins.len);

    std.debug.assert(plugins.len <= contract.plugins_max);

    // Unrolled: a few branches a plugin, and a few an operation.
    @setEvalBranchQuota(1000 + plugins.len * 64 + sdk.operations_max * 8);

    inline for (plugins, list, 0..) |Plugin, *provider, at| {
        const operations = comptime operations: {
            const options = std.meta.fieldNames(@TypeOf(Plugin.options)).len;

            // Each of its options' names against the option and seam names, a byte at a time.
            @setEvalBranchQuota(1000 + options * 64 * 64);

            break :operations plugin_define.get(Plugin, "operations");
        };
        const provided = try arena.alloc(plugin_contracts.Provided, operations.len);

        inline for (operations, 0..) |Operation, index| {
            provided[index] = .{
                .name = Operation.name,
                .input = Shapes(Operation).input,
                .output = Shapes(Operation).output,
            };
        }

        provider.* = .{
            .plugin = Plugin.manifest.name,
            .version = Plugin.manifest.version,
            .operations = provided,
            .records = comptime remote_contract.records_of(Plugin),
            .groups = comptime plugin_define.get(Plugin, "custom_fields"),
            .events = comptime remote_contract.events_of(Plugin),
            .contracts = published_interfaces[at].contracts,
            .dimensions = published_interfaces[at].dimensions,
        };
    }

    return list;
}

/// The compiled-in plugins that use others, each as a user: what the server checks against
/// the installed plugins they name.
pub fn native_users() []const plugin_contracts.User {
    comptime std.debug.assert(bound_plugins.len <= contract.plugins_max);

    return comptime users: {
        var list: []const plugin_contracts.User = &.{};

        // Each plugin's `remotes` looked up against the option and seam names, a byte at a time.
        @setEvalBranchQuota(1000 + bound_plugins.len * 64 * 64);

        for (bound_plugins) |Plugin| {
            const using = remote_contract.user_of(Plugin);

            if (using.remotes.len > 0) {
                list = list ++ &[_]plugin_contracts.User{using};
            }
        }

        break :users list;
    };
}

fn type_owners(comptime declared: anytype) [declared.len]sdk.TypeOwner {
    comptime std.debug.assert(declared.len <= 64 * 64);

    var owners: [declared.len]sdk.TypeOwner = undefined;

    for (declared, &owners) |each, *owner| {
        owner.* = .{
            .handle = each.def.handle,
            .owner = each.owner,
        };
    }

    return owners;
}

/// Each compiled-in plugin's API day, from its manifest.
fn plugin_apis() [native_plugins.all.len]sdk.PluginApi {
    comptime {
        std.debug.assert(native_plugins.all.len <= 1 << 10);

        var out: [native_plugins.all.len]sdk.PluginApi = undefined;

        for (native_plugins.all, 0..) |Plugin, index| {
            out[index] = .{
                .name = Plugin.manifest.name,
                .api = Plugin.manifest.api,
            };
        }

        return out;
    }
}

/// The core's operations and middleware belong to no plugin.
fn core_owners(comptime count: u32) [count][]const u8 {
    return @splat("");
}

const core_hooks_len = project.hooks.len + messaging.hooks.len + branches.hooks.len +
    merge.hooks.len;

pub const registry: sdk.Registry = .{
    .operations = &core_operations ++ native_plugins.merged_operations,
    .namespaces = &core_namespaces ++ native_plugins.merged_namespaces,
    .policies = native_plugins.merged_policies,
    .hooks = &project.hooks ++ messaging.hooks ++ branches.hooks ++ merge.hooks ++
        native_plugins.merged_hooks,
    .operation_owners = &core_owners(core_operations.len) ++
        native_plugins.merged_operation_owners,
    .hook_owners = &core_owners(core_hooks_len) ++
        native_plugins.merged_hook_owners,
    .jobs = native_plugins.merged_jobs,
    .job_owners = native_plugins.merged_job_owners,
    .type_owners = &type_owners(native_plugins.merged_content_types),
    .plugin_grants = native_plugins.merged_plugin_grants,
    .plugin_apis = &plugin_apis(),
    .schemas = native_plugins.merged_schemas,
    .migrations = &db.migrations.core,
    .bootstrap = &bootstrap,
    .log = activity.log,
    .removal = removal.prepare,
    .own_removal = removal.own_work,
    .core_job = job.run_core,
};

pub const SDK = sdk.SDK(registry);

comptime {
    // A deprecated operation's `instead` names one this Publr runs that is not on its way
    // out too: a caller told to move must have somewhere to go.
    @setEvalBranchQuota(1000 + registry.operations.len * 64);

    for (registry.operations) |Operation| {
        const found = sdk.operation.deprecation(Operation) orelse continue;

        if (found.instead.len > 0) {
            check_instead(Operation.name, found.instead);
        }
    }
}

comptime {
    // A legacy operation (`api_date.zig`) is on its way out from the day it is made, and
    // stands in for an operation this Publr runs.
    @setEvalBranchQuota(1000 + registry.operations.len * 64);

    for (registry.operations) |Operation| {
        if (sdk.api_date.parse(Operation.name) == null) {
            continue;
        }

        if (sdk.operation.deprecation(Operation) == null) {
            @compileError(Operation.name ++ ": a legacy operation is `deprecated`, with the " ++
                "day it goes");
        }

        check_legacy(Operation.name);
    }
}

fn check_legacy(comptime name: []const u8) void {
    comptime {
        @setEvalBranchQuota(1000 + registry.operations.len * (name.len + 16));

        const legacy = sdk.api_date.parse(name).?;

        for (registry.operations) |Current| {
            if (legacy.is_of(Current.name)) {
                return;
            }
        }

        @compileError(name ++ ": a legacy operation stands in for one Publr runs");
    }
}

fn check_instead(comptime name: []const u8, comptime instead: []const u8) void {
    comptime {
        @setEvalBranchQuota(1000 + registry.operations.len * (instead.len + 16));

        for (registry.operations) |Other| {
            if (!std.mem.eql(u8, Other.name, instead)) {
                continue;
            }

            if (sdk.operation.deprecation(Other) != null) {
                @compileError(name ++ ": `deprecated.instead` names " ++ instead ++
                    ", which is deprecated too");
            }

            return;
        }

        @compileError(name ++ ": `deprecated.instead` names " ++ instead ++ ", which Publr lacks");
    }
}

pub const Kinds = kind_registry.Registry(&kind_registry.core ++ native_plugins.merged_field_kinds);

/// The kinds the project knows: the build's, then its installed plugins' (`with_kinds`),
/// as the context carries them.
pub fn kinds(ctx: *const sdk.Ctx) []const kind_registry.Kind {
    std.debug.assert(ctx.now_ms >= 0);

    if (ctx.kinds) |known| {
        return known;
    }

    const sandboxed = ctx.sandboxed_plugins orelse return Kinds.all;

    return sandboxed.kinds() orelse Kinds.all;
}

pub fn find_kind(ctx: *const sdk.Ctx, id: []const u8) ?kind_registry.Kind {
    return kind_registry.find(kinds(ctx), id);
}

/// The kinds `known` and those `manifests` bring, each under its plugin's name: one already
/// known, or past the most a project holds, is left out and logged.
pub fn with_kinds(
    arena: std.mem.Allocator,
    known: []const kind_registry.Kind,
    manifests: []const model_sandboxed_plugin.Manifest,
) error{OutOfMemory}![]const kind_registry.Kind {
    std.debug.assert(known.len > 0);

    var list: std.ArrayList(kind_registry.Kind) = .empty;

    try list.appendSlice(arena, known);

    for (manifests) |manifest| {
        for (manifest.field_kinds) |declared| {
            const id = try std.fmt.allocPrint(arena, "{s}.{s}", .{ manifest.name, declared.name });
            const fits = id.len <= kind_registry.id_len_max and
                list.items.len < kind_registry.kinds_max and
                kind_registry.find(list.items, id) == null;

            if (!fits) {
                std.log.warn("plugins: the field kind {s} is left out", .{id});
                continue;
            }

            try list.append(arena, field_kinds.installed(id, declared));
        }
    }

    return if (list.items.len == known.len) known else list.items;
}

const model_sandboxed_plugin = @import("../model/sandboxed_plugin.zig");
const field_kinds = @import("../sdk/plugin/field_kinds.zig");
/// The location rules compiled-in plugins bring (`loyalty.tier`).
pub const location_rules = native_plugins.merged_location_rules;

/// Every plugin's location rules: compiled-in plugins', then the installed ones' from their
/// manifests, run in the sandbox.
pub fn all_location_rules(ctx: *const sdk.Ctx) error{OutOfMemory}![]const PluginRule {
    std.debug.assert(ctx.now_ms >= 0);

    const sandboxed = ctx.sandboxed_plugins orelse return location_rules;
    var list: std.ArrayList(PluginRule) = .empty;

    try list.appendSlice(ctx.arena, location_rules);

    for (sandboxed.manifests()) |manifest| {
        for (manifest.location_rules) |rule| {
            const id = try std.fmt.allocPrint(ctx.arena, "{s}.{s}", .{ manifest.name, rule.name });

            try list.append(ctx.arena, location_rule_define.installed(id, rule.label));
        }
    }

    return list.items;
}

const PluginRule = @import("../model/field_group.zig").PluginRule;
const location_rule_define = @import("../sdk/plugin/location_rules.zig");
/// The columns compiled-in plugins add to lists they don't own.
pub const columns = native_plugins.merged_columns;

/// Every plugin's columns on lists it doesn't own: compiled-in plugins', then the installed
/// ones' from their manifests.
pub fn all_columns(ctx: *const sdk.Ctx) error{OutOfMemory}![]const Column {
    std.debug.assert(ctx.now_ms >= 0);

    const sandboxed = ctx.sandboxed_plugins orelse return columns;
    var list: std.ArrayList(Column) = .empty;

    try list.appendSlice(ctx.arena, columns);

    for (sandboxed.manifests()) |manifest| {
        for (manifest.columns) |column| {
            const own = std.mem.startsWith(u8, column.field, manifest.name) and
                column.field.len > manifest.name.len + 1 and
                column.field[manifest.name.len] == '.';

            if (!own or column.list.len == 0) {
                continue;
            }

            try list.append(ctx.arena, .{
                .plugin = manifest.name,
                .list = column.list,
                .field = column.field,
                .label = column.label,
                .kind = column.kind,
                .stored = column.stored,
            });
        }
    }

    return list.items;
}

pub const Column = @import("../sdk/plugin/column_define.zig").Column;

/// Every plugin's taxonomies on other plugins' types: compiled-in plugins', then the
/// installed ones' from their manifests.
pub fn taxonomy_registrations(ctx: *const sdk.Ctx) error{OutOfMemory}![]const TaxonomyRegistered {
    std.debug.assert(ctx.now_ms >= 0);

    const compiled = native_plugins.merged_taxonomy_registrations;
    const sandboxed = ctx.sandboxed_plugins orelse return compiled;
    var list: std.ArrayList(TaxonomyRegistered) = .empty;

    try list.appendSlice(ctx.arena, compiled);

    for (sandboxed.manifests()) |manifest| {
        for (manifest.register_taxonomies) |entry| {
            try list.append(ctx.arena, .{
                .plugin = manifest.name,
                .taxonomy = entry.taxonomy,
                .to = entry.to,
            });
        }
    }

    return list.items;
}

pub const TaxonomyRegistered = @import("../sdk/plugin/taxonomies.zig").Registered;

/// Whether the plugin `name` runs here: compiled in, or installed and enabled.
pub fn plugin_present(ctx: *const sdk.Ctx, name: []const u8) bool {
    std.debug.assert(name.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    inline for (native_plugins.all) |Plugin| {
        if (std.mem.eql(u8, Plugin.manifest.name, name)) {
            return true;
        }
    }

    const sandboxed = ctx.sandboxed_plugins orelse return false;

    for (sandboxed.manifests()) |manifest| {
        if (std.mem.eql(u8, manifest.name, name)) {
            return true;
        }
    }

    return false;
}

pub const Filters = filter_registry.Registry(&filter_registry.core);

/// The webhooks the native plugins declare, and the plugin of each.
pub const webhooks = native_plugins.merged_webhooks;
pub const webhook_owners = native_plugins.merged_webhook_owners;
/// The sign-in providers the native plugins declare, offered or not.
/// Core's own first (going from one copy of the site to another), then the plugins'.
pub const sign_in_providers: []const @import("../model/sign_in.zig").Declared =
    &[_]@import("../model/sign_in.zig").Declared{
        branch_operations.sign_in_provider,
    } ++ native_plugins.merged_sign_in_providers;
/// The providers the native plugins register into contracts.
pub const providers = native_plugins.merged_providers;
/// The types of user the native plugins register.
pub const user_types = native_plugins.merged_user_types;
/// Each compiled-in plugin's published interface: its contracts and dimensions, as data.
pub const published_interfaces: []const @import("../sdk/published.zig").Interface = each: {
    const published = @import("../sdk/published.zig");
    var out: [bound_plugins.len]published.Interface = undefined;

    for (bound_plugins, &out) |Plugin, *slot| {
        slot.* = published.of(Plugin);
    }

    const done = out;

    break :each &done;
};
pub const plugin_routes = native_plugins.merged_routes;
pub const row_actions = native_plugins.merged_row_actions;
pub const pages = native_plugins.merged_pages;
pub const menu = native_plugins.merged_menu;
pub const icons = native_plugins.merged_icons;
pub const panels = native_plugins.merged_panels;
pub const bars = native_plugins.merged_bars;
pub const registered_statuses = native_plugins.merged_registered_statuses;

/// The access statuses and moves compiled-in plugins add, in plugin order.
pub const access_statuses = merged: {
    var list: []const @import("../model/access.zig").Status = &.{};

    for (bound_plugins) |Plugin| {
        list = list ++ @import("../sdk/plugin/access_define.zig").statuses_of(Plugin);
    }

    const done = list;

    break :merged done;
};

/// The compiled-in plugins' keys operations, by full name.
pub const access_keys = merged: {
    var list: []const @import("../model/access.zig").KeysBy = &.{};

    for (bound_plugins) |Plugin| {
        const operation = @import("../sdk/plugin/access_define.zig").keys_of(Plugin);

        if (operation.len > 0) {
            list = list ++ &[_]@import("../model/access.zig").KeysBy{.{
                .plugin = Plugin.manifest.name,
                .operation = Plugin.manifest.name ++ "." ++ operation,
            }};
        }
    }

    const done = list;

    break :merged done;
};

/// The compiled-in plugins' rules, each with its operation by full name.
pub const access_rules = merged: {
    var list: []const @import("../model/access.zig").Rule = &.{};

    for (bound_plugins) |Plugin| {
        for (@import("../sdk/plugin/access_define.zig").rules_of(Plugin)) |declared| {
            list = list ++ &[_]@import("../model/access.zig").Rule{.{
                .name = declared.name,
                .plugin = Plugin.manifest.name,
                .kind = declared.kind,
                .operation = Plugin.manifest.name ++ "." ++ declared.operation,
            }};
        }
    }

    const done = list;

    break :merged done;
};

pub const access_transitions = merged: {
    @setEvalBranchQuota(1000 + bound_plugins.len * 256);

    var list: []const @import("../model/access.zig").Transition = &.{};

    for (bound_plugins) |Plugin| {
        list = list ++ @import("../sdk/plugin/access_define.zig").transitions_of(Plugin);
    }

    const done = list;

    break :merged done;
};
pub const sign_in_at = native_plugins.merged_sign_in_at;
pub const admin_brand = native_plugins.merged_admin_brand;
pub const app_picker_segment = native_plugins.merged_app_picker_segment;
pub const dimensions = native_plugins.merged_dimensions;
/// The operation listing the site's copies (`branch.list`); none in the browser build,
/// which keeps no copies.
pub const copies_list: ?[]const u8 = if (builtin.os.tag == .wasi)
    null
else
    branch_operations.List.name;
pub const hosted = native_plugins.merged_hosted;
pub const translations = native_plugins.merged_translations;
pub const stateful_plugins = native_plugins.merged_stateful;
/// Core's own (branches) first, then the plugins'.
pub const operator_commands = &branches.operator_commands ++
    native_plugins.merged_operator_commands;
pub const forwards = forwards: {
    const all = &branches.forwards ++ native_plugins.merged_forwards;

    @import("../sdk/plugin/route.zig").assert_forwards_distinct(all);

    break :forwards all;
};
pub const before_command = native_plugins.merged_before_command;
pub const serving = native_plugins.merged_serving;

/// Once the schema is applied: the declared types and fields, then each plugin's own
/// `bootstrap`, as that plugin, in name order.
fn bootstrap(ctx: *sdk.Ctx) sdk.Error!void {
    @import("std").debug.assert(ctx.caller == .system);
    @import("std").debug.assert(ctx.db.transaction_depth == 0);
    try media.bootstrap(ctx);
    try ai.bootstrap(ctx);
    try design_operations.bootstrap(ctx);
    try queries_read(ctx);
    try plugin_types.apply_all(ctx);
    try apply_declared_roles(ctx);
    _ = try @import("../operations/role/stale.zig").drop_compiled(ctx);

    inline for (native_plugins.all) |Plugin| {
        if (comptime plugin_define.has(Plugin, "bootstrap")) {
            try @import("../sdk/plugin/bootstrap_run.zig").run(
                ctx,
                Plugin.manifest.name,
                plugin_define.get(Plugin, "bootstrap"),
            );
        }
    }
}

/// Each built-in plugin's prepared GROQ texts parse, as an installed plugin's do when it is
/// installed: one that does not stops the boot, naming the plugin, the query and why.
fn queries_read(ctx: *sdk.Ctx) sdk.Error!void {
    @import("std").debug.assert(ctx.caller == .system);

    for (plugin_queries) |prepared| {
        const queries = prepared.queries;

        plugin_lifecycle.queries_read(ctx, prepared.plugin, queries) catch |err| {
            if (ctx.failure) |failure| {
                std.log.err("{s}", .{failure.message});
            }

            return err;
        };
    }
}

/// Core's roles, then each built-in plugin's, as each owner declares them.
pub fn apply_declared_roles(ctx: *sdk.Ctx) sdk.Error!void {
    @import("std").debug.assert(ctx.caller == .system);
    @import("std").debug.assert(role_registry.core.len > 0);

    try sdk.stored_roles.apply(ctx, role_registry.owner_core, &role_registry.core);

    for (plugin_roles) |declared| {
        try sdk.stored_roles.declare(ctx, declared.plugin, declared.roles);
    }
}

const PreparedQuery = @import("../sdk/plugin/prepared_queries.zig").Query;

const PluginQueries = struct {
    plugin: []const u8,
    queries: []const PreparedQuery,
};

/// Each compiled-in plugin's prepared GROQ texts, read from its docs once.
const plugin_queries: []const PluginQueries = each: {
    @setEvalBranchQuota((bound_plugins.len + 1) * 4096);

    var out: [bound_plugins.len]PluginQueries = undefined;

    for (bound_plugins, &out) |Plugin, *slot| {
        slot.* = .{
            .plugin = Plugin.manifest.name,
            .queries = if (@hasDecl(Plugin, "docs"))
                @import("../sdk/plugin/prepared_queries.zig").of(Plugin.docs)
            else
                &.{},
        };
    }

    const done = out;

    break :each &done;
};

const PluginRoles = struct {
    plugin: []const u8,
    roles: []const role_registry.Declared,
};

/// Each compiled-in plugin's roles, worked out once, never in a call's evaluation: its
/// budget follows from the plugins and the roles each may declare.
const plugin_roles: []const PluginRoles = each: {
    @setEvalBranchQuota((bound_plugins.len + 1) * (role_registry.roles_max + 1) * 64);

    var out: [bound_plugins.len]PluginRoles = undefined;

    for (bound_plugins, &out) |Plugin, *slot| {
        slot.* = .{
            .plugin = Plugin.manifest.name,
            .roles = @import("../sdk/plugin.zig").roles_of(Plugin),
        };
    }

    const done = out;

    break :each &done;
};
