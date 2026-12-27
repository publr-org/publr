//! The manifest of an installed plugin, as it travels in the module's `publr` custom section:
//! generated at build time from the plugin's declarations, read by the host before anything
//! runs. One shape for both, so they cannot drift.
const std = @import("std");
const site_script_model = @import("../../model/site_script.zig");
const admin_slots = @import("../../publr/plugin/admin_slots.zig");
const plugin_define = @import("bound.zig");
const runtime = @import("sandboxed.zig");
const sdk_operation = @import("../operation.zig");
const sandboxed_plugin = @import("../../model/sandboxed_plugin.zig");
const job_define = @import("../../publr/plugin/job_define.zig");
const help = @import("../help.zig");
const find_hint = @import("../../publr/hint.zig");
const shapes = @import("../../model/contract.zig");
const model_decimal = @import("../../model/decimal.zig");

/// The name of the custom section the manifest travels in.
pub const section_name = "publr";
/// The plugin's source a built module carries (`[{ "path", "text" }]`): what the install
/// gate runs the plugin checks over.
pub const source_section_name = "publr.source";
/// The plugin's translations (`[Translation]`, PO text and all), when it brings any: read
/// into the host's catalogues as the plugin loads, kept out of the manifest it re-reads.
pub const translations_section_name = "publr.translations";
/// The browser half of the plugin's views, when they keep state or answer clicks: the stores
/// its lowering registers, served at `<admin>/plugin/<name>/stores.js` for its frame.
pub const stores_section_name = "publr.stores";
/// The plugin's site components (`components/<Name>.publr`, `[{ "name", "text" }]`), when it
/// brings any: apps import them as a compiled-in plugin's (`plugin:<name>/<Name>`), and a
/// provider's `.component` is drawn in its contract owner's slot.
pub const components_section_name = "publr.components";
/// The plugin's interactive components (`interactive/*.ptsx`), when it brings any, built for a
/// place with no compiler: `{ "components", "render", "browser", "classes" }`, the render as
/// JavaScript (`sdk.sandboxed_plugins.Interactive`).
pub const interactive_section_name = "publr.interactive";
/// What a module exports for each item of Publr or of another plugin its code reaches
/// (`publr_uses:call:money.texts`): `plugin check` lists them in the manifest's `uses`.
pub const uses_prefix = "publr_uses:";
pub const format = sandboxed_plugin.format;

pub const Manifest = sandboxed_plugin.Manifest;
pub const Operation = sandboxed_plugin.Operation;
pub const Field = sandboxed_plugin.Field;
pub const Hook = sandboxed_plugin.Hook;

pub fn of(comptime Plugin: type) Manifest {
    comptime {
        // A part for the plugin and one for each thing it declares: never a fixed quota.
        const published = @import("../published.zig");

        @setEvalBranchQuota(200_000 +
            published.declared_count(Plugin) * published.branches_per_declared);

        const contract = @import("../plugin.zig");

        runtime.assert_sandboxable(Plugin);

        return .{
            .name = Plugin.manifest.name,
            .version = Plugin.manifest.version,
            .summary = Plugin.manifest.summary,
            .api = Plugin.manifest.api,
            .translates = Plugin.manifest.translates,
            .locale = Plugin.manifest.locale,
            .namespaces = namespaces_of(Plugin),
            .operations = operations_of(Plugin),
            .hooks = hooks_of(Plugin),
            .jobs = jobs_of(Plugin),
            .webhooks = webhooks_of(Plugin),
            .location_rules = location_rules_of(Plugin),
            .field_kinds = field_kinds_of(Plugin),
            .permissions = runtime.permissions_of(Plugin),
            .secrets = @import("secret_define.zig").declared_of(Plugin),
            .depends_on = plugin_define.get(Plugin, "depends_on"),
            .limits = if (plugin_define.has(Plugin, "limits"))
                plugin_define.get(Plugin, "limits")
            else
                .{},
            .content_types = plugin_define.get(Plugin, "content_types"),
            .taxonomies = plugin_define.get(Plugin, "taxonomies"),
            .register_taxonomies = plugin_define.get(Plugin, "register_taxonomies"),
            .custom_fields = contract.custom_fields_of(Plugin),
            .roles = contract.roles_of(Plugin),
            .user_types = contract.user_types_of(Plugin),
            .statuses = @import("flows.zig").registered_of(Plugin),
            .access_statuses = @import("access_define.zig").statuses_of(Plugin),
            .access_transitions = @import("access_define.zig").transitions_of(Plugin),
            .access_keys = @import("access_define.zig").keys_of(Plugin),
            .access_rules = @import("access_define.zig").rules_of(Plugin),
            .sign_in_providers = @import("sign_in_define.zig").declared_of(Plugin),
            .internal_records = plugin_define.get(Plugin, "internal_records"),
            .ledger = @import("../../publr/plugin/ledger_define.zig").declared_of(Plugin),
            .remotes = @import("remote_contract.zig").uses_of(Plugin),
            .events = @import("remote_contract.zig").events_of(Plugin),
            .compatible_with = plugin_define.get(Plugin, "compatible_with"),
            .request = request_of(Plugin),
            .site_scripts = site_scripts_of(Plugin),
            .request_hooks = runtime.request_hooks_of(Plugin).len,
            .providers = @import("../contract.zig").registered_of(Plugin),
            .contracts = @import("../contract.zig").owned_of(Plugin),
            .pages = pages_of(Plugin),
            .onboarding = steps_of(Plugin),
            .menu = @import("menus.zig").entries_of(Plugin),
            .icons = @import("menus.zig").icons_of(Plugin),
            .panels = panels_of(Plugin),
            .bars = bars_of(Plugin),
            .columns = columns_of(Plugin),
            .row_actions = row_actions_of(Plugin),
            // The rest of `main.zig`'s `//!`, past its first line: shown on its page.
            .about = Plugin.settings_text,
            .left_out = runtime.left_out(Plugin),
            .queries = @import("prepared_queries.zig").of(docs_of(Plugin)),
            .dimensions = @import("dimensions.zig").declared_of(Plugin),
            .warnings = if (@hasDecl(docs_of(Plugin), "warnings"))
                &docs_of(Plugin).warnings
            else
                &.{},
            .messages = if (@hasDecl(docs_of(Plugin), "messages"))
                &docs_of(Plugin).messages
            else
                &.{},
        };
    }
}

/// The scripts it may put on pages (`.site_scripts`), as the manifest carries them: each
/// `.{ .name, .reason, .src }` or `.{ .name, .reason, .file = @embedFile(...) }`.
pub fn site_scripts_of(comptime Plugin: type) []const sandboxed_plugin.SiteScript {
    comptime {
        std.debug.assert(Plugin.manifest.name.len > 0);

        if (!plugin_define.has(Plugin, "site_scripts")) {
            return &.{};
        }

        const site_script = @import("../../model/site_script.zig");
        var list: []const sandboxed_plugin.SiteScript = &.{};
        var budget: u32 = 2_000;

        for (plugin_define.get(Plugin, "site_scripts")) |given| {
            const Given = @TypeOf(given);
            const made: sandboxed_plugin.SiteScript = .{
                .name = given.name,
                .reason = given.reason,
                .src = if (@hasField(Given, "src")) given.src else "",
                .body = if (@hasField(Given, "file")) given.file else "",
                .settings = if (@hasField(Given, "settings"))
                    settings_of(given.settings)
                else
                    &.{},
            };

            // Each file is read byte by byte for `</script`: a budget by their lengths, each
            // at most the 64 KiB a file may hold.
            budget += 16 * @as(u32, @intCast(@min(made.body.len, site_script.body_bytes_max + 1)));
            @setEvalBranchQuota(budget);

            if (site_script.problem(made)) |why| {
                @compileError("plugin " ++ Plugin.manifest.name ++ ": site script `" ++
                    made.name ++ "` needs " ++ why);
            }

            for (list) |before| {
                if (std.mem.eql(u8, before.name, made.name)) {
                    @compileError("plugin " ++ Plugin.manifest.name ++ ": two site scripts " ++
                        "named `" ++ made.name ++ "`");
                }
            }

            list = list ++ &[_]sandboxed_plugin.SiteScript{made};
        }

        if (list.len > site_script.scripts_max) {
            @compileError("plugin " ++ Plugin.manifest.name ++ ": at most 8 site scripts");
        }

        const done = list[0..list.len].*;

        return &done;
    }
}

/// A site script's `.settings` tuple as the model's list: each `.name`, `.label`, and
/// optionally `.help` and `.required`.
fn settings_of(comptime given: anytype) []const site_script_model.Setting {
    comptime {
        const Setting = site_script_model.Setting;
        var list: []const Setting = &.{};

        std.debug.assert(given.len <= 64);

        for (given) |one| {
            const One = @TypeOf(one);

            list = list ++ &[_]Setting{.{
                .name = one.name,
                .label = one.label,
                .help = if (@hasField(One, "help")) one.help else "",
                .required = if (@hasField(One, "required")) one.required else false,
            }};
        }

        const done = list[0..list.len].*;

        return &done;
    }
}

/// What it reads of visitors' requests (`.request`), as the manifest carries it.
pub fn request_of(comptime Plugin: type) sandboxed_plugin.RequestReads {
    comptime {
        std.debug.assert(Plugin.manifest.name.len > 0);

        if (!plugin_define.has(Plugin, "request")) {
            return .{};
        }

        const given = plugin_define.get(Plugin, "request");
        var made: sandboxed_plugin.RequestReads = .{};

        if (@hasField(@TypeOf(given), "query")) {
            made.query = names_of(given.query);
        }

        if (@hasField(@TypeOf(given), "cookies")) {
            made.cookies = names_of(given.cookies);
        }

        if (@hasField(@TypeOf(given), "redirects")) {
            var list: []const sandboxed_plugin.Redirect = &.{};

            for (given.redirects) |redirect| {
                list = list ++ &[_]sandboxed_plugin.Redirect{.{
                    .prefix = redirect.prefix,
                    .operation = redirect.operation,
                }};
            }

            made.redirects = list;
        }

        if (@hasField(@TypeOf(given), "gates")) {
            var list: []const sandboxed_plugin.Redirect = &.{};

            for (given.gates) |gate| {
                list = list ++ &[_]sandboxed_plugin.Redirect{.{
                    .prefix = gate.prefix,
                    .operation = gate.operation,
                }};
            }

            made.gates = list;
        }

        const RequestReads = sandboxed_plugin.RequestReads;
        const too_many = made.query.len + made.cookies.len > RequestReads.names_max or
            made.redirects.len > RequestReads.redirects_max or
            made.gates.len > RequestReads.redirects_max;

        if (too_many) {
            @compileError("plugin " ++ Plugin.manifest.name ++ ": `.request` names at most 16 " ++
                "query parameters and cookies, 8 redirects and 8 gates");
        }

        const done = made;

        return done;
    }
}

/// A list of names as written (`.{ "ref", "utm_source" }`, or `&.{ ... }`).
fn names_of(comptime given: anytype) []const []const u8 {
    comptime {
        var list: []const []const u8 = &.{};

        std.debug.assert(given.len <= 64);

        for (given) |name| {
            list = list ++ &[_][]const u8{name};
        }

        const done = list;

        return done;
    }
}

/// Its field kinds made with `publr.field.kind`: the host runs their `validate` and `text`.
fn field_kinds_of(comptime Plugin: type) []const sandboxed_plugin.FieldKind {
    comptime {
        const field_kind_define = @import("../../publr/plugin/field_kind_define.zig");
        var list: []const sandboxed_plugin.FieldKind = &.{};

        std.debug.assert(Plugin.manifest.name.len > 0);

        for (field_kind_define.definitions_of(Plugin)) |Definition| {
            list = list ++ &[_]sandboxed_plugin.FieldKind{
                @import("field_kinds.zig").manifested(Definition, Plugin.docs),
            };
        }

        const done = list;

        return done;
    }
}

/// Its location rules, by name and label: the host runs their `values` and `matches`.
fn location_rules_of(comptime Plugin: type) []const sandboxed_plugin.LocationRule {
    comptime {
        var list: []const sandboxed_plugin.LocationRule = &.{};

        std.debug.assert(Plugin.manifest.name.len > 0);

        for (@import("location_rules.zig").given_of(Plugin)) |given| {
            list = list ++ &[_]sandboxed_plugin.LocationRule{.{
                .name = given.name,
                .label = given.label,
            }};
        }

        const done = list;

        return done;
    }
}

/// Its columns on lists it doesn't own, as the host draws them.
fn columns_of(comptime Plugin: type) []const sandboxed_plugin.Column {
    comptime {
        std.debug.assert(Plugin.manifest.name.len > 0);

        var list: []const sandboxed_plugin.Column = &.{};

        for (@import("column_define.zig").columns_of(Plugin)) |column| {
            list = list ++ &[_]sandboxed_plugin.Column{.{
                .list = column.list,
                .field = column.field,
                .label = column.label,
                .kind = column.kind,
                .stored = column.stored,
            }};
        }

        const done = list;

        return done;
    }
}

fn operations_of(comptime Plugin: type) []const Operation {
    comptime {
        std.debug.assert(Plugin.manifest.name.len > 0);

        var list: []const Operation = &.{};

        for (operation_types(Plugin)) |Declared| {
            if (sdk_operation.values.problem(Declared)) |message| {
                @compileError(message);
            }

            if (sdk_operation.lists.problem(Declared)) |message| {
                @compileError(message);
            }

            list = list ++ &[_]Operation{.{
                .name = Declared.name,
                .kind = if (Declared.kind == .read) .read else .write,
                .description = Declared.description,
                .details = Declared.details,
                .find_words = find_hint.find_words(Declared),
                .hint_fields = if (find_hint.hint_of(Declared)) |hint| hint.fields else &.{},
                .hint_says = if (find_hint.hint_of(Declared)) |hint| hint.says else "",
                .open = Declared.open,
                .public_api = Declared.public_api,
                .example = Declared.example_json,
                .example_out = Declared.example_out_json,
                .untrusted_callers = Declared.untrusted_callers,
                .answer = Declared.answer,
                .limit = if (Declared.limit) |limit| limit.per_minute else 0,
                .destructive = sdk_operation.destroys(Declared),
                .fields = fields_of(Declared, docs_of(Plugin)),
                .input = shapes.describe(Declared.In),
                .output = shapes.describe(Declared.Out),
                .secret = @import("../trail.zig").secret_of(Declared),
                .uploads = if (@hasDecl(Declared, "uploads")) Declared.uploads else &.{},
                .checked = Declared.checked,
                .who_may_call = Declared.who_may_call,
                .deprecated = sdk_operation.deprecation_text(Declared),
            }};
        }

        return list;
    }
}

/// The plugin's onboarding steps, each naming its read and save; one whose operations take
/// the host's context is left out with them.
fn steps_of(comptime Plugin: type) []const sandboxed_plugin.Step {
    comptime {
        const declared = @import("../../publr/plugin/onboarding_define.zig").steps_of(Plugin);
        const takes = @import("context.zig").takes_plugin_ctx;
        var list: []const sandboxed_plugin.Step = &.{};

        std.debug.assert(declared.len <= 8);

        for (declared) |step| {
            if (takes(step.read.run) and takes(step.save.run)) {
                list = list ++ &[_]sandboxed_plugin.Step{.{
                    .title = step.title,
                    .description = step.description,
                    .read = step.read.name,
                    .save = step.save.name,
                    .fields = step.fields,
                }};
            }
        }

        return list;
    }
}

/// The plugin's pages whose operation runs in the sandbox; one that takes the host's
/// context is left out with its operation.
fn pages_of(comptime Plugin: type) []const sandboxed_plugin.Page {
    comptime {
        const declared = admin_slots.pages_of(Plugin);
        var list: []const sandboxed_plugin.Page = &.{};

        std.debug.assert(declared.len <= admin_slots.pages_max);

        for (declared) |page| {
            const takes = @import("context.zig").takes_plugin_ctx;

            if (page.tabs) {
                list = list ++ &[_]sandboxed_plugin.Page{.{
                    .path = page.path,
                    .label = page.label,
                    .icon = page.icon,
                    .hidden = page.menu != null,
                    .tabs = true,
                }};
            } else if (page.form) |form| {
                const suggests = if (form.suggest) |Suggest| takes(Suggest.run) else true;
                const previews = if (form.preview) |Preview| takes(Preview.run) else true;

                if (!takes(form.read.run) or !takes(form.save.run) or !suggests or !previews) {
                    continue;
                }

                list = list ++ &[_]sandboxed_plugin.Page{.{
                    .path = page.path,
                    .label = page.label,
                    .icon = page.icon,
                    .read = form.read.name,
                    .save = form.save.name,
                    .only_one = form.only_one,
                    .blank_in_one = form.blank_in_one,
                    .suggest = if (form.suggest) |Suggest| Suggest.name else "",
                    .preview = if (form.preview) |Preview| Preview.name else "",
                    .hidden = page.menu != null,
                    .parent = page.parent,
                    .action_label = if (page.action) |action| action.label else "",
                    .action_href = if (page.action) |action| action.href else "",
                    .top_bar = top_bar_of(page),
                }};
            } else if (takes(page.operation.?.run)) {
                list = list ++ &[_]sandboxed_plugin.Page{.{
                    .path = page.path,
                    .label = page.label,
                    .icon = page.icon,
                    .operation = page.operation.?.name,
                    .hidden = page.menu != null or page.record.len > 0,
                    .bare = page.bare,
                    .record = page.record,
                    .parent = page.parent,
                    .action_label = if (page.action) |action| action.label else "",
                    .action_href = if (page.action) |action| action.href else "",
                    .top_bar = top_bar_of(page),
                }};
            }
        }

        return list;
    }
}

/// A page's place in the top bar, its count named; none when its count takes the host's
/// context.
fn top_bar_of(comptime page: admin_slots.Page) ?sandboxed_plugin.TopBar {
    comptime {
        std.debug.assert(page.path.len > 0);

        const shown = page.top_bar orelse return null;
        const Count = shown.count orelse return .{};
        const takes = @import("context.zig").takes_plugin_ctx;

        return if (takes(Count.run)) .{
            .count = Count.name,
        } else null;
    }
}

fn bars_of(comptime Plugin: type) []const sandboxed_plugin.Bar {
    comptime {
        var bars: []const sandboxed_plugin.Bar = &.{};

        std.debug.assert(Plugin.manifest.name.len > 0);

        for (admin_slots.bars_of(Plugin)) |bar| {
            bars = bars ++ &[_]sandboxed_plugin.Bar{.{
                .place = @tagName(bar.place),
                .operation = bar.operation.name,
            }};
        }

        return bars;
    }
}

fn panels_of(comptime Plugin: type) []const sandboxed_plugin.Panel {
    comptime {
        var panels: []const sandboxed_plugin.Panel = &.{};

        std.debug.assert(Plugin.manifest.name.len > 0);

        for (admin_slots.panels_of(Plugin)) |panel| {
            panels = panels ++ &[_]sandboxed_plugin.Panel{.{
                .type = panel.type,
                .label = panel.label,
                .operation = panel.operation.name,
                .field = panel.field,
            }};
        }

        return panels;
    }
}

fn row_actions_of(comptime Plugin: type) []const sandboxed_plugin.RowAction {
    comptime {
        var actions: []const sandboxed_plugin.RowAction = &.{};

        std.debug.assert(Plugin.manifest.name.len > 0);

        for (admin_slots.row_actions_of(Plugin)) |action| {
            actions = actions ++ &[_]sandboxed_plugin.RowAction{.{
                .slot = action.slot,
                .label = action.label,
                .path = action.path,
                .kind = action.kind,
                .operation = action.operation.name,
            }};
        }

        return actions;
    }
}

fn hooks_of(comptime Plugin: type) []const Hook {
    comptime {
        std.debug.assert(Plugin.manifest.name.len > 0);

        var list: []const Hook = &.{};

        for (runtime.runtime_entries(Plugin)) |entry| {
            const Declared = entry.declaration;
            const stage: Hook.Stage = switch (entry.stage) {
                .operation, .job => continue,
                .rule_values, .rule_matches => continue,
                .kind_validate, .kind_text, .kind_editor, .dimension_options => continue,
                .request => continue,
                .before => .before,
                .after => .after,
                .event => .event,
                .modify => .modify,
            };
            const target = switch (stage) {
                .event => Declared.event,
                .modify => Declared.pattern,
                .before, .after => Declared.operation,
            };

            list = list ++ &[_]Hook{.{
                .stage = stage,
                .target = target,
                .reason = Declared.reason,
                .about = if (@hasDecl(Declared, "about")) Declared.about else "",
            }};
        }

        return list;
    }
}

fn jobs_of(comptime Plugin: type) []const sandboxed_plugin.Job {
    comptime {
        std.debug.assert(Plugin.manifest.name.len > 0);

        var list: []const sandboxed_plugin.Job = &.{};
        var jobs: []const type = &.{};

        for (runtime.runtime_entries(Plugin)) |entry| {
            if (entry.stage == .job) {
                jobs = jobs ++ &[_]type{entry.declaration};
            }
        }

        job_define.names_apart(Plugin.manifest.name, plugin_define.get(Plugin, "operations"), jobs);

        for (runtime.runtime_entries(Plugin)) |entry| {
            if (entry.stage != .job) {
                continue;
            }

            const Job = entry.declaration;

            list = list ++ &[_]sandboxed_plugin.Job{.{
                .name = Job.verb,
                .schedule = job_define.schedule_of_job(Job),
                .answers = job_define.OutOf(Job) != void,
                .work = job_define.work_of_job(Job),
            }};
        }

        return list;
    }
}

fn webhooks_of(comptime Plugin: type) []const sandboxed_plugin.Webhook {
    comptime {
        std.debug.assert(Plugin.manifest.name.len > 0);

        var list: []const sandboxed_plugin.Webhook = &.{};

        for (@import("../plugin.zig").webhooks_of(Plugin)) |Webhook| {
            list = list ++ &[_]sandboxed_plugin.Webhook{.{
                .name = Webhook.name,
                .secret = Webhook.secret,
                .signature = Webhook.signature,
                .body = Webhook.body,
                .delivery_id = Webhook.delivery_id,
            }};
        }

        return list;
    }
}

fn namespaces_of(comptime Plugin: type) []const sandboxed_plugin.Namespace {
    comptime {
        std.debug.assert(Plugin.manifest.name.len > 0);

        var list: []const sandboxed_plugin.Namespace = &.{};

        for (plugin_define.get(Plugin, "namespaces")) |namespace| {
            list = list ++ &[_]sandboxed_plugin.Namespace{.{
                .name = namespace.name,
                .summary = namespace.summary,
                .details = namespace.details,
            }};
        }

        return list;
    }
}

/// `Docs`: the plugin's words, where a value of a set finds its own (`///` on it).
pub fn fields_of(comptime Declared: type, comptime Docs: type) []const Field {
    comptime {
        std.debug.assert(Declared.name.len > 0);

        var list: []const Field = &.{};

        for (
            std.meta.fieldNames(Declared.In),
            std.meta.fieldTypes(Declared.In),
            @typeInfo(Declared.In).@"struct".field_attrs,
        ) |field_name, FieldType, field_attrs| {
            list = list ++ &[_]Field{.{
                .name = field_name,
                .shape = shape_of(FieldType),
                .required = field_attrs.defaultValue(FieldType) == null,
                .doc = sdk_operation.field_doc(Declared, "field_docs", field_name),
                .label = help.type_label(FieldType),
                .values = values_of(FieldType),
                .words = words_of(FieldType, Docs),
                .fields = item_fields_of(FieldType, Docs),
                .places = places_of(FieldType),
                .least = range_of(FieldType)[0],
                .most = range_of(FieldType)[1],
            }};
        }

        return list;
    }
}

/// A list of structs' item fields, when each is plain; none for anything else.
fn item_fields_of(comptime Type: type, comptime Docs: type) []const Field {
    comptime {
        std.debug.assert(@typeInfo(Type) != .@"fn");

        const info = @typeInfo(Type);

        if (info != .pointer or info.pointer.size != .slice) {
            return &.{};
        }

        const Item = info.pointer.child;

        if (@typeInfo(Item) != .@"struct" or is_reference(Item)) {
            return &.{};
        }

        var list: []const Field = &.{};

        for (
            std.meta.fieldNames(Item),
            std.meta.fieldTypes(Item),
            @typeInfo(Item).@"struct".field_attrs,
        ) |field_name, FieldType, field_attrs| {
            const places = places_of(FieldType);
            const shape = if (places != null) .string else shape_of(FieldType);

            if (shape == .strings or shape == .json) {
                return &.{};
            }

            list = list ++ &[_]Field{.{
                .name = field_name,
                .shape = shape,
                .required = field_attrs.defaultValue(FieldType) == null,
                .label = help.type_label(FieldType),
                .values = values_of(FieldType),
                .words = words_of(FieldType, Docs),
                .default = default_text(FieldType, field_attrs),
                .places = places,
                .least = range_of(FieldType)[0],
                .most = range_of(FieldType)[1],
            }};
        }

        return list;
    }
}

/// The places a decimal keeps, one that may be null too; null for any other type.
fn places_of(comptime Type: type) ?u8 {
    comptime {
        std.debug.assert(@typeInfo(Type) != .@"fn");

        return switch (@typeInfo(Type)) {
            .optional => |optional| places_of(optional.child),
            .@"struct" => if (@hasDecl(Type, "decimal_places")) Type.decimal_places else null,
            else => null,
        };
    }
}

/// The least and the most a whole number of `Type` may be, one that may be null too; nulls
/// for any other type, and for one that takes every 64-bit number.
fn range_of(comptime Type: type) [2]?i64 {
    comptime {
        std.debug.assert(@typeInfo(Type) != .@"fn");

        const none: [2]?i64 = .{ null, null };

        return switch (@typeInfo(Type)) {
            .optional => |optional| range_of(optional.child),
            .int => if (std.math.minInt(Type) <= std.math.minInt(i64))
                none
            else
                .{ std.math.minInt(Type), @min(std.math.maxInt(Type), std.math.maxInt(i64)) },
            else => none,
        };
    }
}

fn shape_of(comptime Type: type) Field.Shape {
    comptime {
        std.debug.assert(@typeInfo(Type) != .@"fn");

        return switch (@typeInfo(Type)) {
            .optional => |optional| shape_of(optional.child),
            .bool => .boolean,
            .int => .integer,
            .float => .number,
            .@"enum" => .string,
            .pointer => |pointer| if (pointer.child == u8)
                .string
            else if (help.listable(pointer.child) or is_reference(pointer.child))
                .strings
            else
                .json,
            .@"struct" => if (is_reference(Type)) .string else .json,
            else => .json,
        };
    }
}

const is_reference = @import("remote_fields.zig").is_reference;

/// The names a value may take: an enum's, or a list of them's; none for anything else.
fn values_of(comptime Type: type) []const []const u8 {
    comptime {
        std.debug.assert(@typeInfo(Type) != .@"fn");

        const Named = enum_of(Type) orelse return &.{};
        var names: []const []const u8 = &.{};

        for (std.meta.fieldNames(Named)) |name| {
            names = names ++ &[_][]const u8{name};
        }

        return names;
    }
}

/// The plugin's words; none for one bound without them (a test's).
pub fn docs_of(comptime Plugin: type) type {
    comptime {
        std.debug.assert(Plugin.manifest.name.len > 0);

        return if (@hasDecl(Plugin, "docs")) Plugin.docs else plugin_define.Words(.{});
    }
}

/// A field's default as a form writes it (`{symbol}{amount}`, `period`, `true`); empty for
/// none or one of another shape.
fn default_text(
    comptime Value: type,
    comptime attrs: std.builtin.Type.Struct.FieldAttributes,
) []const u8 {
    comptime {
        std.debug.assert(@typeInfo(Value) != .@"fn");

        const value = attrs.defaultValue(Value) orelse return "";

        return switch (@typeInfo(Value)) {
            .bool => if (value) "true" else "false",
            .@"enum" => @tagName(value),
            .int, .float => std.fmt.comptimePrint("{d}", .{value}),
            .pointer => if (Value == []const u8) value else "",
            .@"struct" => if (@hasDecl(Value, "decimal_places")) decimal: {
                var buffer: [model_decimal.text_len_max]u8 = undefined;
                const text = model_decimal.short(value.text(&buffer));
                const kept = text[0..text.len].*;

                break :decimal &kept;
            } else "",
            else => "",
        };
    }
}

/// Each value's words, the first line of the `///` on it; none when no value has any.
fn words_of(comptime Type: type, comptime Docs: type) []const []const u8 {
    comptime {
        std.debug.assert(@typeInfo(Type) != .@"fn");

        const Named = enum_of(Type) orelse return &.{};
        var words: []const []const u8 = &.{};
        var any = false;

        for (std.meta.fieldNames(Named)) |name| {
            const said = Docs.first(@typeName(Named) ++ "." ++ name) orelse "";

            any = any or said.len > 0;
            words = words ++ &[_][]const u8{said};
        }

        return if (any) words else &.{};
    }
}

fn enum_of(comptime Type: type) ?type {
    comptime {
        std.debug.assert(@typeInfo(Type) != .@"fn");

        const Named = switch (@typeInfo(Type)) {
            .optional => |optional| optional.child,
            .pointer => |pointer| if (pointer.child == u8) return null else pointer.child,
            else => Type,
        };

        return if (@typeInfo(Named) == .@"enum") Named else null;
    }
}

/// Writes the manifest as JSON: what the build puts in the module's custom section, each
/// operation's `--help` rendered into it.
pub fn write(
    comptime Plugin: type,
    arena: std.mem.Allocator,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    const manifest = comptime of(Plugin);
    const declared = comptime operation_types(Plugin);
    var operations: [declared.len]Operation = manifest.operations[0..declared.len].*;

    comptime std.debug.assert(manifest.operations.len == declared.len);
    std.debug.assert(manifest.format == format);

    inline for (declared, &operations) |Declared, *described| {
        var text: std.Io.Writer.Allocating = .init(arena);

        help.command(Declared, &text.writer) catch return error.WriteFailed;
        described.help = text.written();
    }

    var complete = manifest;

    complete.operations = &operations;
    // An answer many operations share is written once.
    sandboxed_plugin.share_shapes(arena, &complete) catch return error.WriteFailed;

    // JSON at the edge: the plugin's manifest, a file shipped with its module.
    try std.json.Stringify.value(complete, .{
        .emit_null_optional_fields = false,
    }, writer);
}

/// The operations' declarations, in the manifest's order.
fn operation_types(comptime Plugin: type) []const type {
    comptime {
        var list: []const type = &.{};

        for (runtime.runtime_entries(Plugin)) |entry| {
            if (entry.stage == .operation) {
                list = list ++ &[_]type{entry.declaration};
            }
        }

        std.debug.assert(list.len <= runtime.runtime_entries(Plugin).len);

        return list;
    }
}

test "a list with a decimal among its items' fields keeps every column" {
    const public = @import("../../publr/root.zig");
    const Offer = struct {
        code: []const u8,
        rate: public.Decimal(8) = .{
            .units = 23_450_000,
        },
        least: ?public.Decimal(2) = null,
        days: ?u8 = null,
        at: i64 = 0,
    };
    const fields = comptime item_fields_of([]const Offer, plugin_define.Words(.{}));

    try std.testing.expectEqual(@as(usize, 5), fields.len);
    try std.testing.expectEqual(@as(?u8, null), fields[0].places);
    try std.testing.expectEqual(@as(?u8, 8), fields[1].places);
    // As text, so a Publr that knows no decimals draws it as one line.
    try std.testing.expectEqual(sandboxed_plugin.Field.Shape.string, fields[1].shape);
    try std.testing.expectEqualStrings("0.2345", fields[1].default);
    try std.testing.expectEqual(@as(?u8, 2), fields[2].places);
    try std.testing.expectEqualStrings("", fields[2].default);
    try std.testing.expectEqual(@as(?i64, 0), fields[3].least);
    try std.testing.expectEqual(@as(?i64, 255), fields[3].most);
    try std.testing.expectEqual(@as(?i64, null), fields[4].least);
}

test "a plugin's manifest names its operation, fields, hook and record" {
    const public = @import("../../publr/operation.zig");
    const PluginCtx = @import("context.zig").PluginCtx;
    const hook_define = @import("../../publr/plugin/hook_define.zig");
    const Greeting = struct {
        note: []const u8,
    };
    const In = struct {
        who: []const u8,
        times: u32 = 1,
    };
    const Out = struct {
        text: []const u8,
    };
    const Docs = plugin_define.Words(.{
        .{ "main", "Test plugin: greets, and keeps the greetings as records" },
        .{ "operation:greet", "Greet someone\n\nExample:\n  in: { \"who\": \"world\" }\n" ++
            "  out: { \"text\": \"hello, world\" }" },
        .{ @typeName(In) ++ ".who", "Whom to greet" },
        .{ @typeName(In) ++ ".times", "How many times" },
        .{ @typeName(Out) ++ ".text", "The greeting" },
        .{ @typeName(Greeting), "Greeting" },
        .{ @typeName(Greeting) ++ ".note", "Note" },
        .{ "hook:0", "Says when someone was greeted" },
    });
    const Greet = @import("../../publr/plugin/operation_define.zig").define(In, Out, .{
        .name = "greet",
        .kind = .write,
        .deprecated = .{
            .since = "0.1.0",
            .removed_on = "2027-03-01",
            .migration = "Greet through greeter.hello.",
        },
        .run = struct {
            fn run(_: *PluginCtx, in: In) public.Error!Out {
                return .{
                    .text = in.who,
                };
            }
        }.run,
    });
    const Module = struct {
        pub const plugin = plugin_define.define(.{
            .name = "greeter",
            .version = "0.1.0",
        }, .{
            .records = &.{@import("../../publr/plugin/record_define.zig").define(Greeting, .{
                .name = "greeter.greeting",
            })},
            .permissions = &.{.{
                .key = "records.write",
                .reason = "Keeps every greeting as a record",
            }},
            .operations = &.{Greet},
            .hooks = &.{hook_define.after(Greet, struct {
                fn run(_: *PluginCtx, _: *In, _: *const Out) public.Error!void {}
            }.run)},
        });
    };
    const Greeter = plugin_define.Bind(Module, Docs);
    const manifest = comptime of(Greeter);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var buffer: [16384]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);

    try write(Greeter, arena_state.allocator(), &writer);

    const text = writer.buffered();

    try std.testing.expectEqualStrings("greeter", manifest.name);
    try std.testing.expectEqual(@as(usize, 1), manifest.hooks.len);
    try std.testing.expectEqualStrings("greeter.greet", manifest.hooks[0].target);
    try std.testing.expectEqual(@as(usize, 1), manifest.operations.len);
    try std.testing.expectEqual(Field.Shape.string, manifest.operations[0].fields[0].shape);
    try std.testing.expect(manifest.operations[0].fields[0].required);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"records.write\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"greeter.greeting\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Usage: publr greeter") != null);
    // An installed plugin's callers are told it is on its way out, as a compiled-in one's.
    try std.testing.expectEqualStrings(
        "greeter.greet is deprecated since 0.1.0 and removed on 2027-03-01. " ++
            "Greet through greeter.hello.",
        manifest.operations[0].deprecated,
    );
}
