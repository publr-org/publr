//! The site's plugins in its languages: which translation plugins each has, what the
//! marketplace's index for a language would add, and installing them, alone
//! (`plugin.install_language`) or with the plugins they translate (`plugin.install`).
const std = @import("std");
pub const public = @import("../../publr/operations/plugin/translations.zig");
const sdk = @import("../../sdk.zig");
const store = @import("../../store.zig");
const registry = @import("../../server/registry.zig");
const catalog = @import("../ai/catalog.zig");
const jobs = @import("../job.zig");
const dimensions = @import("../dimensions.zig");
const missing = @import("missing.zig");
const translation_plugin = @import("../../sdk/plugin/translation_plugin.zig");
const plugin_label = @import("../../model/plugin_label.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const core = translation_plugin.core;

pub const operations = [_]type{ Translations, InstallLanguage };

/// A translation plugin here: what it translates, into what.
const Held = struct {
    translates: []const u8,
    locale: []const u8,
};

/// Every translation plugin here, compiled in or installed.
fn held_of(ctx: *Ctx) Error![]const Held {
    std.debug.assert(ctx.now_ms >= 0);

    var held: std.ArrayList(Held) = .empty;

    inline for (registry.native_translations) |Plugin| {
        held.append(ctx.arena, .{
            .translates = Plugin.manifest.translates,
            .locale = Plugin.manifest.locale,
        }) catch return error.OutOfMemory;
    }

    for (try store.sandboxed_plugins.translations(ctx.db, ctx.arena)) |row| {
        held.append(ctx.arena, .{
            .translates = row.translates,
            .locale = row.locale,
        }) catch return error.OutOfMemory;
    }

    return held.items;
}

fn holds(held: []const Held, translates: []const u8, locale: []const u8) bool {
    std.debug.assert(translates.len > 0);

    for (held) |one| {
        const same = std.mem.eql(u8, one.translates, translates) and
            std.mem.eql(u8, one.locale, locale);

        if (same) {
            return true;
        }
    }

    return false;
}

/// Core's words (`publr`) and every plugin here that is not a translation plugin, by name,
/// each with its name for people.
fn plugins_of(ctx: *Ctx) Error![]const public.Translated {
    std.debug.assert(ctx.now_ms >= 0);

    var out: std.ArrayList(public.Translated) = .empty;

    out.append(ctx.arena, .{
        .name = core,
        .label = "Publr",
    }) catch return error.OutOfMemory;

    inline for (registry.listed_native) |Plugin| {
        out.append(ctx.arena, .{
            .name = Plugin.manifest.name,
            .label = plugin_label.of(Plugin.manifest.name, Plugin.manifest.summary),
        }) catch return error.OutOfMemory;
    }

    for (try store.sandboxed_plugins.plugins_named(ctx.db, ctx.arena)) |row| {
        out.append(ctx.arena, .{
            .name = row.name,
            .label = plugin_label.of(row.name, row.summary),
        }) catch return error.OutOfMemory;
    }

    return out.items;
}

/// The site's languages other than English, by locale in lowercase: each admin language a
/// translation of core's words brings, then each content language.
pub fn site_languages(ctx: *Ctx) Error![]const public.Language {
    std.debug.assert(ctx.now_ms >= 0);

    var out: std.ArrayList(public.Language) = .empty;

    if (ctx.translations) |view| {
        for (try view.spoken(view.context, ctx.arena)) |spoken| {
            try add_language(ctx, &out, spoken.locale, spoken.label);
        }
    }

    const content = dimensions.addressed_values(ctx) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => &.{},
    };

    for (content) |value| {
        try add_language(ctx, &out, value.code, value.label);
    }

    return out.items;
}

fn add_language(
    ctx: *Ctx,
    out: *std.ArrayList(public.Language),
    code: []const u8,
    label: []const u8,
) Error!void {
    std.debug.assert(out.items.len <= 1024);

    const locale = std.ascii.allocLowerString(ctx.arena, code) catch return error.OutOfMemory;
    const english = std.mem.eql(u8, locale, "en") or std.mem.startsWith(u8, locale, "en-");

    if (english or !translation_plugin.valid_locale(locale)) {
        return;
    }

    for (out.items) |known| {
        if (std.mem.eql(u8, known.locale, locale)) {
            return;
        }
    }

    out.append(ctx.arena, .{
        .locale = locale,
        .label = if (label.len > 0) label else locale,
    }) catch return error.OutOfMemory;
}

/// What the marketplace's index for `locale` adds for `plugins`: the translation plugins
/// not here yet, core's first, and the plugins it has none for.
pub const Plan = struct {
    entries: []const catalog.Entry,
    lacking: []const []const u8,
};

pub fn plan(ctx: *Ctx, plugins: []const []const u8, locale: []const u8) Error!Plan {
    std.debug.assert(locale.len > 0);
    std.debug.assert(plugins.len <= 1024);

    const index = try runnable(ctx, try catalog.read_translations(ctx, locale), plugins);
    const held = try held_of(ctx);
    const core_entry = entry_for(index, core);
    const core_here = holds(held, core, locale);
    var entries: std.ArrayList(catalog.Entry) = .empty;
    var lacking: std.ArrayList([]const u8) = .empty;
    var core_wanted = false;

    for (plugins) |plugin| {
        if (holds(held, plugin, locale)) {
            continue;
        }

        const found = entry_for(index, plugin);
        // A plugin's translation requires core's in its language.
        const grounded = std.mem.eql(u8, plugin, core) or core_here or core_entry != null;

        if (found == null or !grounded) {
            lacking.append(ctx.arena, plugin) catch return error.OutOfMemory;
            continue;
        }

        if (std.mem.eql(u8, plugin, core)) {
            core_wanted = true;
            continue;
        }

        core_wanted = core_wanted or !core_here;
        entries.append(ctx.arena, found.?) catch return error.OutOfMemory;
    }

    if (core_wanted) {
        entries.insert(ctx.arena, 0, core_entry.?) catch return error.OutOfMemory;
    }

    return .{
        .entries = entries.items,
        .lacking = lacking.items,
    };
}

/// Core's translation and those of `plugins` in the index, each in the newest version this
/// Publr runs; one with none is left out, as if it were not translated yet.
fn runnable(
    ctx: *Ctx,
    index: catalog.Index,
    plugins: []const []const u8,
) Error!catalog.Index {
    std.debug.assert(index.translations.len <= 1024);

    var kept: std.ArrayList(catalog.Entry) = .empty;

    for (index.translations) |entry| {
        const wanted = std.mem.eql(u8, entry.translates, core) or
            named(plugins, entry.translates);

        if (entry.name.len == 0 or !wanted) {
            continue;
        }

        const version = try catalog.chosen(ctx, entry, "");

        if (version.module.len > 0) {
            kept.append(ctx.arena, version) catch return error.OutOfMemory;
        }
    }

    return .{
        .translations = kept.items,
    };
}

fn named(names: []const []const u8, name: []const u8) bool {
    std.debug.assert(names.len <= 1024);

    for (names) |one| {
        if (std.mem.eql(u8, one, name)) {
            return true;
        }
    }

    return false;
}

fn entry_for(index: catalog.Index, translates: []const u8) ?catalog.Entry {
    std.debug.assert(translates.len > 0);

    for (index.translations) |entry| {
        if (std.mem.eql(u8, entry.translates, translates) and entry.name.len > 0) {
            return entry;
        }
    }

    return null;
}

/// The translation plugins the marketplace has for `plugins` in every language the site
/// has: what installing those plugins installs with them.
pub fn wanted_with(ctx: *Ctx, plugins: []const []const u8) Error![]const catalog.Entry {
    std.debug.assert(plugins.len <= 1024);

    var out: std.ArrayList(catalog.Entry) = .empty;

    for (try site_languages(ctx)) |language| {
        const planned = try plan(ctx, plugins, language.locale);

        for (planned.entries) |entry| {
            if (!listed(out.items, entry.name)) {
                out.append(ctx.arena, entry) catch return error.OutOfMemory;
            }
        }
    }

    return out.items;
}

fn listed(entries: []const catalog.Entry, name: []const u8) bool {
    std.debug.assert(name.len > 0);

    for (entries) |entry| {
        if (std.mem.eql(u8, entry.name, name)) {
            return true;
        }
    }

    return false;
}

pub const Translations = struct {
    pub const shape = public.Translations;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        _ = in;

        const held = try held_of(ctx);
        const plugins = try plugins_of(ctx);
        const languages = try site_languages(ctx);
        const rows = ctx.arena.dupe(public.Translated, plugins) catch return error.OutOfMemory;

        for (rows) |*row| {
            row.locales = try locales_of(ctx, held, row.name);
        }

        const shown = ctx.arena.dupe(public.Language, languages) catch return error.OutOfMemory;

        for (shown) |*language| {
            var lacking: std.ArrayList([]const u8) = .empty;

            for (rows) |row| {
                if (!holds(held, row.name, language.locale)) {
                    lacking.append(ctx.arena, row.name) catch return error.OutOfMemory;
                }
            }

            language.lacking = lacking.items;
        }

        return .{
            .plugins = rows,
            .languages = shown,
            .packs = try packs_of(ctx),
        };
    }
};

fn packs_of(ctx: *Ctx) Error![]const public.Pack {
    std.debug.assert(ctx.now_ms >= 0);

    var out: std.ArrayList(public.Pack) = .empty;

    inline for (registry.native_translations) |Plugin| {
        out.append(ctx.arena, .{
            .name = Plugin.manifest.name,
            .version = Plugin.manifest.version,
            .mode = .native,
            .enabled = true,
        }) catch return error.OutOfMemory;
    }

    for (try store.sandboxed_plugins.translations(ctx.db, ctx.arena)) |row| {
        out.append(ctx.arena, .{
            .name = row.name,
            .version = row.version,
            .mode = .sandboxed,
            .enabled = row.enabled,
            .module_missing = try missing.is(ctx, row.hash),
        }) catch return error.OutOfMemory;
    }

    return out.items;
}

fn locales_of(ctx: *Ctx, held: []const Held, plugin: []const u8) Error![]const []const u8 {
    std.debug.assert(plugin.len > 0);

    var out: std.ArrayList([]const u8) = .empty;

    for (held) |one| {
        if (std.mem.eql(u8, one.translates, plugin)) {
            out.append(ctx.arena, one.locale) catch return error.OutOfMemory;
        }
    }

    return out.items;
}

const invalid_locale: sdk.operation.Failure = .{
    .name = "InvalidLocale",
    .status = 422,
    .message = "A language is its code in lowercase: pl, pt-br",
};

pub const InstallLanguage = struct {
    pub const shape = public.InstallLanguage;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const Installed = shape.Installed;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.db.transaction_depth >= 1);

        if (!translation_plugin.valid_locale(in.locale)) {
            return ctx.fail(invalid_locale);
        }

        return .{
            .asked = try jobs.ask(ctx, "install_language", Asked{
                .locale = in.locale,
            }),
        };
    }
};

pub const Asked = struct {
    asked: []const u8 = "",
    locale: []const u8,
};

/// The `install_language` job: the language's translation plugins the marketplace has for
/// core's words and every plugin here, installed and enabled; the plugins it has none for
/// named in the answer.
pub fn install_language_job(ctx: *Ctx, in: Asked) Error!void {
    std.debug.assert(ctx.job.len > 0);
    std.debug.assert(in.asked.len > 0);

    const plugins = try plugins_of(ctx);
    const names = ctx.arena.alloc([]const u8, plugins.len) catch return error.OutOfMemory;

    for (plugins, names) |plugin, *one| {
        one.* = plugin.name;
    }

    const planned = try plan(ctx, names, in.locale);
    const market = @import("market.zig");
    const installed = market.add_and_enable(ctx, planned.entries) catch |err| {
        if (err == error.OutOfMemory) {
            return error.OutOfMemory;
        }

        return jobs.fail(ctx, in.asked, jobs.problem_of(ctx, err));
    };

    return jobs.answer(ctx, in.asked, public.InstallLanguage.Installed{
        .names = installed,
        .lacking = planned.lacking,
    });
}
