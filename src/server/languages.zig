//! The admin's languages: one catalogue per language the plugins bring PO files for, built
//! once when the server starts from every file in that language, each domain's words apart
//! (`model/i18n/catalog.zig`). English is the source text and needs none.
const std = @import("std");
const public_operation = @import("../publr/operation.zig");
const model = @import("../model.zig");
const registry = @import("registry.zig");
const runtime = @import("runtime");
const SdkMessage = @import("../sdk/context.zig").Message;

const Catalog = model.i18n.Catalog;
const Source = model.i18n.catalog.Source;
const OwnedTranslation = @import("../sdk/plugin.zig").OwnedTranslation;

pub const languages_max: u32 = 64;

pub const Language = struct {
    locale: []const u8,
    label: []const u8,
    catalog: Catalog,
    /// The catalogue as the browser and the render's script engine read it:
    /// `globalThis.__publr_messages = { rule, domains: { <domain>: { <key>: forms } } }`.
    script: []const u8,
};

const Coverage = @import("../sdk/context.zig").Coverage;
const coverage_of = @import("languages/coverage.zig").of;
/// An installed plugin's marked messages, as its manifest lists them.
pub const Marked = @import("languages/coverage.zig").Marked;

/// What a render's `runtime.Translator` reads: a language's catalogue, and whose words a
/// message no compiler stamped with its domain is (the app's own on an app's page, the
/// core's in the admin).
pub const Speaking = struct {
    catalog: *const Catalog,
    domain: []const u8 = "",
    /// Words whose owner the caller cannot name (`ctx.translate`): any domain's.
    anywhere: bool = false,
};

/// A catalogue's text for a message, as `runtime.Translator.lookup` asks it; `context` is a
/// `*const Speaking`.
pub fn lookup(
    context: *const anyopaque,
    domain: []const u8,
    message_context: []const u8,
    id: []const u8,
    plural: []const u8,
    count: ?f64,
) ?[]const u8 {
    const speaking: *const Speaking = @ptrCast(@alignCast(context));
    const whose = if (domain.len > 0) domain else speaking.domain;
    const counted = if (plural.len > 0) count else null;

    std.debug.assert(id.len > 0);

    if (speaking.anywhere) {
        return speaking.catalog.anywhere(whose, message_context, id, counted);
    }

    return speaking.catalog.lookup(whose, message_context, id, counted);
}

/// The render's translator for `language`, a message no compiler stamped being `domain`'s
/// (empty: the core's).
pub fn translator_of(
    arena: std.mem.Allocator,
    language: *const Language,
    domain: []const u8,
) error{OutOfMemory}!*const runtime.Translator {
    std.debug.assert(language.locale.len > 0);

    const speaking = try arena.create(Speaking);
    const translator = try arena.create(runtime.Translator);

    speaking.* = .{
        .catalog = &language.catalog,
        .domain = domain,
    };
    translator.* = .{
        .context = speaking,
        .lookup = lookup,
    };

    return translator;
}

pub const Languages = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    list: []const Language,
    /// Each language over each domain's messages.
    coverage: []const Coverage = &.{},
    /// The installed plugins' translations, beside the compiled-in ones (`set_installed`),
    /// in memory of their own.
    installed: []const OwnedTranslation = &.{},
    /// The installed plugins' marked messages: their domains' coverage.
    marked: []const Marked = &.{},
    installed_arena: ?std.heap.ArenaAllocator = null,
    /// The apps' own words (`<app>/i18n/<locale>.po`), each app its own domain, beside the
    /// plugins' (`set_apps`), in memory of their own.
    apps: []const OwnedTranslation = &.{},
    apps_arena: ?std.heap.ArenaAllocator = null,

    /// The plugins' PO files, by language. A file the language's plural rule cannot take
    /// stops the server, naming the language: its translations would land on wrong counts.
    pub fn init(languages: *Languages, gpa: std.mem.Allocator) !void {
        std.debug.assert(registry.translations.len <= 1024);

        languages.gpa = gpa;
        languages.installed = &.{};
        languages.marked = &.{};
        languages.installed_arena = null;
        languages.apps = &.{};
        languages.apps_arena = null;
        languages.arena = .init(gpa);
        errdefer languages.arena.deinit();

        languages.list = try build(languages.arena.allocator(), registry.translations);
        const arena = languages.arena.allocator();

        languages.coverage = try coverage_of(arena, languages.list, registry.translations, &.{});
    }

    /// The view operations read the languages through (`Ctx.translations`).
    pub fn view(languages: *const Languages) @import("../sdk/context.zig").Translations {
        std.debug.assert(languages.list.len <= languages_max);

        return .{
            .context = languages,
            .coverage = read_coverage,
            .say = say,
            .spoken = read_spoken,
        };
    }

    pub fn deinit(languages: *Languages) void {
        std.debug.assert(languages.list.len <= languages_max);

        languages.arena.deinit();

        if (languages.installed_arena) |*arena| {
            arena.deinit();
        }

        if (languages.apps_arena) |*arena| {
            arena.deinit();
        }

        languages.* = undefined;
    }

    /// The installed plugins' translations, as their modules brought them, and the
    /// messages each marks: copied, and the catalogues built again with them. A file that
    /// does not build leaves every installed one out, logged; the
    /// server's own words stay.
    pub fn set_installed(
        languages: *Languages,
        brought: []const OwnedTranslation,
        marked: []const Marked,
    ) !void {
        std.debug.assert(brought.len <= 1024);
        std.debug.assert(marked.len <= 1024);

        const none = brought.len == 0 and languages.installed.len == 0 and marked.len == 0 and
            languages.marked.len == 0;

        if (none) {
            return;
        }

        var copies: std.heap.ArenaAllocator = .init(languages.gpa);
        errdefer copies.deinit();

        const kept = try deep_copy(copies.allocator(), brought);
        const kept_marked = try copy_marked(copies.allocator(), marked);
        const before = languages.installed_arena;

        languages.installed = kept;
        languages.marked = kept_marked;
        languages.installed_arena = copies;

        languages.rebuild() catch |err| {
            std.log.err("languages: the installed plugins' translations are left out: {t}", .{err});
            languages.installed = &.{};
            try languages.rebuild();
        };

        if (before) |old| {
            var used = old;

            used.deinit();
        }
    }

    /// The apps' own PO files, as the apps loaded now bring them: copied, and the catalogues
    /// built again with them. A file that does not build leaves every app's out, logged; the
    /// plugins' words stay.
    pub fn set_apps(languages: *Languages, brought: []const OwnedTranslation) !void {
        std.debug.assert(brought.len <= 1024);
        std.debug.assert(languages.apps.len <= 1024);

        if (brought.len == 0 and languages.apps.len == 0) {
            return;
        }

        var copies: std.heap.ArenaAllocator = .init(languages.gpa);
        errdefer copies.deinit();

        const kept = try deep_copy(copies.allocator(), brought);
        const before = languages.apps_arena;

        languages.apps = kept;
        languages.apps_arena = copies;

        languages.rebuild() catch |err| {
            std.log.err("languages: the apps' translations are left out: {t}", .{err});
            languages.apps = &.{};
            try languages.rebuild();
        };

        if (before) |old| {
            var used = old;

            used.deinit();
        }
    }

    /// Every translation: the compiled-in plugins', the installed ones', then the apps'.
    pub fn every(
        languages: *const Languages,
        arena: std.mem.Allocator,
    ) error{OutOfMemory}![]const OwnedTranslation {
        std.debug.assert(languages.installed.len <= 1024);
        std.debug.assert(languages.apps.len <= 1024);

        return std.mem.concat(arena, OwnedTranslation, &.{
            registry.translations,
            languages.installed,
            languages.apps,
        });
    }

    fn rebuild(languages: *Languages) !void {
        std.debug.assert(languages.installed.len <= 1024);
        std.debug.assert(languages.apps.len <= 1024);

        var fresh: std.heap.ArenaAllocator = .init(languages.gpa);
        errdefer fresh.deinit();

        const arena = fresh.allocator();
        const all = try languages.every(arena);
        const list = try build(arena, all);
        const coverage = try coverage_of(arena, list, all, languages.marked);

        languages.arena.deinit();
        languages.arena = fresh;
        languages.list = list;
        languages.coverage = coverage;
    }

    /// Every language the catalogues hold, by locale and label: what the admin may speak.
    pub fn spoken(languages: *const Languages) []const Language {
        std.debug.assert(languages.list.len <= languages_max);

        return languages.list;
    }

    /// The language, null for English and any language no plugin brings.
    pub fn find(languages: *const Languages, locale: []const u8) ?*const Language {
        std.debug.assert(languages.list.len <= languages_max);

        for (languages.list) |*language| {
            if (std.mem.eql(u8, language.locale, locale)) {
                return language;
            }
        }

        return null;
    }
};

fn build(
    arena: std.mem.Allocator,
    translations: []const OwnedTranslation,
) ![]const Language {
    std.debug.assert(translations.len <= 1024);

    var list: std.ArrayList(Language) = .empty;

    for (translations, 0..) |owned, index| {
        const translation = owned.translation;

        if (seen(translations[0..index], translation.locale)) {
            continue;
        }

        const sources = try sources_of(arena, translations[index..], translation.locale);
        const catalog = Catalog.init(arena, translation.locale, sources) catch |err| {
            std.log.err("languages: the {s} translations: {t}", .{ translation.locale, err });

            return err;
        };

        try list.append(arena, .{
            .locale = translation.locale,
            .label = translation.label,
            .catalog = catalog,
            .script = try script_of(arena, &catalog),
        });
    }

    if (list.items.len > languages_max) {
        return error.TooManyLanguages;
    }

    return list.items;
}

/// `globalThis.__publr_messages = { rule, domains }`: each domain's messages apart, each under
/// its key (its context, `\u0004`, then its text, or its text alone), as its forms.
fn script_of(arena: std.mem.Allocator, catalog: *const Catalog) ![]const u8 {
    std.debug.assert(catalog.locale.len > 0);

    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    var stringify: std.json.Stringify = .{
        .writer = writer,
    };

    try writer.print("globalThis.__publr_messages={{\"rule\":\"{t}\",\"domains\":", .{
        catalog.rule,
    });
    try stringify.beginObject();

    for (catalog.domains.keys(), catalog.domains.values()) |domain, messages| {
        try stringify.objectField(domain);
        try stringify.beginObject();

        var entries = messages.iterator();

        while (entries.next()) |entry| {
            try stringify.objectField(entry.key_ptr.*);
            try stringify.write(entry.value_ptr.*);
        }

        try stringify.endObject();
    }

    try stringify.endObject();
    try writer.writeAll("};\n");

    return out.written();
}

fn say(
    context: *const anyopaque,
    arena: std.mem.Allocator,
    locale: []const u8,
    message: SdkMessage,
) std.mem.Allocator.Error![]const u8 {
    const languages: *const Languages = @ptrCast(@alignCast(context));

    std.debug.assert(message.id.len > 0);
    std.debug.assert(languages.list.len <= languages_max);

    const values = try arena.alloc(runtime.Placeholder, message.values.len);

    for (message.values, values) |given, *value| {
        value.* = .{
            .name = given.name,
            .value = given.value,
        };
    }

    const found = languages.find(locale);
    const speaking: ?Speaking = if (found) |language| .{
        .catalog = &language.catalog,
        .anywhere = message.anywhere,
    } else null;
    const translator: ?runtime.Translator = if (speaking) |*held| .{
        .context = held,
        .lookup = lookup,
    } else null;

    return runtime.translate(arena, if (translator) |*held| held else null, .{
        .domain = message.domain,
        .context = message.context,
        .id = message.id,
        .plural = message.plural,
        .count = message.count,
        .values = values,
    });
}

fn read_spoken(
    context: *const anyopaque,
    arena: std.mem.Allocator,
) std.mem.Allocator.Error![]const @import("../sdk/context.zig").Spoken {
    const languages: *const Languages = @ptrCast(@alignCast(context));

    std.debug.assert(languages.list.len <= languages_max);

    const list = try arena.alloc(@import("../sdk/context.zig").Spoken, languages.list.len);

    for (languages.list, list) |language, *item| {
        item.* = .{
            .locale = language.locale,
            .label = language.label,
        };
    }

    return list;
}

fn read_coverage(context: *const anyopaque) []const Coverage {
    const languages: *const Languages = @ptrCast(@alignCast(context));

    std.debug.assert(languages.list.len <= languages_max);

    return languages.coverage;
}

/// Every PO file in `locale`, each under the domain whose words it translates.
pub fn sources_of(
    arena: std.mem.Allocator,
    translations: []const OwnedTranslation,
    locale: []const u8,
) ![]const Source {
    std.debug.assert(locale.len > 0);

    var sources: std.ArrayList(Source) = .empty;

    for (translations) |owned| {
        if (std.mem.eql(u8, owned.translation.locale, locale)) {
            try sources.append(arena, .{
                .domain = owned.domain,
                .po = owned.translation.po,
            });
        }
    }

    return sources.items;
}

fn seen(earlier: []const OwnedTranslation, locale: []const u8) bool {
    std.debug.assert(locale.len > 0);

    for (earlier) |owned| {
        if (std.mem.eql(u8, owned.translation.locale, locale)) {
            return true;
        }
    }

    return false;
}

test "a language's catalogue: each translation plugin's words under the domain it translates" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const files = [_]OwnedTranslation{
        .{
            .plugin = "language_publr_pl",
            .domain = "publr",
            .translation = .{
                .locale = "pl",
                .label = "Polski",
                .po = "msgid \"Save\"\nmsgstr \"Zapisz\"\n",
            },
        },
        .{
            .plugin = "language_publr_de",
            .domain = "publr",
            .translation = .{
                .locale = "de",
                .label = "Deutsch",
                .po = "msgid \"Save\"\nmsgstr \"Speichern\"\n",
            },
        },
        .{
            .plugin = "language_orders_pl",
            .domain = "orders",
            .translation = .{
                .locale = "pl",
                .label = "Polski",
                .po = "msgid \"Save\"\nmsgstr \"Zachowaj\"\nmsgid \"Trash\"\nmsgstr \"Kosz\"\n",
            },
        },
    };
    const arena = arena_state.allocator();
    const list = try build(arena, &files);
    const polish = &list[0];

    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqualStrings("Zapisz", polish.catalog.lookup("", "", "Save", null).?);
    const orders_save = polish.catalog.lookup("orders", "", "Save", null).?;

    try std.testing.expectEqualStrings("Zachowaj", orders_save);
    try std.testing.expect(polish.catalog.lookup("publr", "", "Trash", null) == null);
    try std.testing.expectEqualStrings("Speichern", list[1].catalog.lookup("", "", "Save", null).?);

    const script = polish.script;

    const core_words = "\"publr\":{\"Save\":[\"Zapisz\"]}";

    try std.testing.expect(std.mem.indexOf(u8, script, core_words) != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "\"orders\":{") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "\"Save\":[\"Zachowaj\"]") != null);

    // A render's translator: a stamped message in its domain, an unstamped one the default's.
    const orders_page = try translator_of(arena, polish, "orders");
    const said = try runtime.translate(arena, orders_page, .{
        .id = "Save",
    });
    const core_said = try runtime.translate(arena, orders_page, .{
        .domain = "publr",
        .id = "Save",
    });

    try std.testing.expectEqualStrings("Zachowaj", said);
    try std.testing.expectEqualStrings("Zapisz", core_said);
}

/// A probe job queued from `asking`, as `job.queue` queues one: with the language of the
/// call that queued it.
fn queued(asking: *@import("../sdk.zig").Ctx, name: []const u8, input: []const u8) !void {
    std.debug.assert(name.len > 0);
    std.debug.assert(input.len > 0);

    try @import("../store/job_queue.zig").push(asking.db, .{
        .plugin = "probe",
        .name = name,
        .input = input,
        .due_at_ms = asking.now_ms,
        .now_ms = asking.now_ms,
        .language = asking.language_queued(),
    });
}

test "queued work speaks the language it was queued in: a job about a Polish record, in Polish" {
    const sdk = @import("../sdk.zig");
    const job_define = @import("../publr/plugin/job_define.zig");
    const QueueCtx = @import("../sdk/plugin/queue.zig").QueueCtx;
    const Probe = struct {
        const In = struct {
            title: []const u8,
        };

        var said: [64]u8 = undefined;
        var said_len: usize = 0;

        fn run(ctx: *QueueCtx, in: In) public_operation.Error!void {
            std.debug.assert(in.title.len > 0);

            const text = ctx.t("{title} is ready", .{
                .title = in.title,
            });

            @memcpy(said[0..text.len], text);
            said_len = text.len;
        }
    };
    const Announce = job_define.define(Probe.In, .{
        .name = "announce",
        .run = Probe.run,
    });
    const Runner = sdk.SDK(.{
        .operations = &.{},
        .jobs = &.{Announce},
        .job_owners = &.{"probe"},
    }).jobs;

    // The plugin's words in Polish, from its translation plugin.
    const files = [_]OwnedTranslation{.{
        .plugin = "language_probe_pl",
        .domain = "probe",
        .translation = .{
            .locale = "pl",
            .label = "Polski",
            .po = "msgid \"{title} is ready\"\nmsgstr \"Gotowe: {title}\"\n",
        },
    }};
    var languages: Languages = .{
        .gpa = std.testing.allocator,
        .arena = .init(std.testing.allocator),
        .list = &.{},
    };
    defer languages.arena.deinit();
    languages.list = try build(languages.arena.allocator(), &files);

    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    // A visitor's request on the Polish page queues it; nobody signed in.
    var request = harness.ctx(.anonymous);

    request.address_code = "pl";
    request.plugin = "probe";

    // Queued as `job.queue` queues it: with the language of the call that queued it.
    try queued(&request, "announce", "{\"title\":\"Zamówienie\"}");

    // The worker runs it later, as the system, knowing nothing of the request.
    var worker = harness.ctx(.system);

    worker.translations = languages.view();

    try std.testing.expectEqual(1, try Runner.drain(&worker, 8));
    try std.testing.expectEqualStrings("Gotowe: Zamówienie", Probe.said[0..Probe.said_len]);

    // Queued with no language, it speaks the site's: English here.
    var english = harness.ctx(.system);

    english.plugin = "probe";

    try queued(&english, "announce", "{\"title\":\"Order\"}");
    try std.testing.expectEqual(1, try Runner.drain(&worker, 8));
    try std.testing.expectEqualStrings("Order is ready", Probe.said[0..Probe.said_len]);
}

test "queued work tells each in their own words: the admin in English, the visitor in Polish" {
    const sdk = @import("../sdk.zig");
    const job_define = @import("../publr/plugin/job_define.zig");
    const QueueCtx = @import("../sdk/plugin/queue.zig").QueueCtx;
    const Probe = struct {
        const In = struct {
            title: []const u8,
            admin: []const u8,
        };

        var said: [3][64]u8 = undefined;
        var said_len: [3]u32 = @splat(0);

        fn keep(slot: u32, text: []const u8) void {
            std.debug.assert(slot < said.len);
            std.debug.assert(text.len <= said[slot].len);

            @memcpy(said[slot][0..text.len], text);
            said_len[slot] = @intCast(text.len);
        }

        fn run(ctx: *QueueCtx, in: In) public_operation.Error!void {
            std.debug.assert(in.title.len > 0);
            std.debug.assert(in.admin.len > 0);

            const values = .{
                .title = in.title,
            };

            keep(0, ctx.t("{title} is ready", values));
            keep(1, ctx.locale(in.admin).t("{title} is ready", values));
            // A guest with no account: the language the work was queued in.
            keep(2, ctx.locale("").t("{title} is ready", values));
        }

        fn kept(slot: u32) []const u8 {
            std.debug.assert(slot < said.len);

            return said[slot][0..said_len[slot]];
        }
    };
    const Tell = job_define.define(Probe.In, .{
        .name = "tell",
        .run = Probe.run,
    });
    const Runner = sdk.SDK(.{
        .operations = &.{},
        .jobs = &.{Tell},
        .job_owners = &.{"probe"},
    }).jobs;

    const files = [_]OwnedTranslation{.{
        .plugin = "language_probe_pl",
        .domain = "probe",
        .translation = .{
            .locale = "pl",
            .label = "Polski",
            .po = "msgid \"{title} is ready\"\nmsgstr \"Gotowe: {title}\"\n",
        },
    }};
    var languages: Languages = .{
        .gpa = std.testing.allocator,
        .arena = .init(std.testing.allocator),
        .list = &.{},
    };
    defer languages.arena.deinit();
    languages.list = try build(languages.arena.allocator(), &files);

    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var request = harness.ctx(.anonymous);

    // The administrator chose English for themselves.
    try @import("../store.zig").settings.set(request.db, "admin_language:u_admin", "en", 1);

    // A visitor's request on the Polish page queues it.
    request.address_code = "pl";
    request.plugin = "probe";

    try queued(&request, "tell", "{\"title\":\"Zamówienie\",\"admin\":\"u_admin\"}");

    var worker = harness.ctx(.system);

    worker.translations = languages.view();

    try std.testing.expectEqual(1, try Runner.drain(&worker, 8));
    try std.testing.expectEqualStrings("Gotowe: Zamówienie", Probe.kept(0));
    try std.testing.expectEqualStrings("Zamówienie is ready", Probe.kept(1));
    try std.testing.expectEqualStrings("Gotowe: Zamówienie", Probe.kept(2));
}

test "an app's own PO file joins the catalogues, its words its own, gone with the app" {
    var languages: Languages = undefined;
    try languages.init(std.testing.allocator);
    defer languages.deinit();

    const words = [_]OwnedTranslation{.{
        .plugin = "shop",
        .domain = "shop",
        .translation = .{
            .locale = "pl",
            .label = "pl",
            .po = "msgid \"Add to bag\"\nmsgstr \"Do koszyka\"\n",
        },
    }};

    try languages.set_apps(&words);

    const polish = languages.find("pl").?;
    const said = polish.catalog.lookup("shop", "", "Add to bag", null).?;

    try std.testing.expectEqualStrings("Do koszyka", said);
    try std.testing.expect(std.mem.indexOf(u8, polish.script, "Do koszyka") != null);

    try languages.set_apps(&.{});

    const left = languages.find("pl");

    const kept = if (left) |language|
        language.catalog.lookup("shop", "", "Add to bag", null)
    else
        null;

    try std.testing.expect(kept == null);
}

test "a plugin's words reach a Polish admin through its translation plugin, counted against them" {
    var languages: Languages = undefined;
    try languages.init(std.testing.allocator);
    defer languages.deinit();

    const brought = [_]OwnedTranslation{ .{
        .plugin = "language_publr_pl",
        .domain = "publr",
        .translation = .{
            .locale = "pl",
            .label = "Polski",
            .po = "msgid \"Save\"\nmsgstr \"Zapisz\"\n",
        },
    }, .{
        .plugin = "language_orders_pl",
        .domain = "orders",
        .translation = .{
            .locale = "pl",
            .label = "Polski",
            .po = "msgid \"Paid\"\nmsgstr \"Opłacone\"\nmsgid \"Save\"\nmsgstr \"Zachowaj\"\n",
        },
    } };
    const marked = [_]Marked{.{
        .plugin = "orders",
        .messages = &.{ .{ "", "Paid" }, .{ "", "Shipped" } },
    }};

    try languages.set_installed(&brought, &marked);

    const polish = languages.find("pl").?;

    const catalog = &polish.catalog;

    try std.testing.expectEqualStrings("Opłacone", catalog.lookup("orders", "", "Paid", null).?);

    // The same English in two domains: each its own translation.
    try std.testing.expectEqualStrings("Zachowaj", catalog.lookup("orders", "", "Save", null).?);
    try std.testing.expectEqualStrings("Zapisz", catalog.lookup("publr", "", "Save", null).?);

    var found: ?@import("../sdk/context.zig").Coverage = null;

    for (languages.coverage) |coverage| {
        if (std.mem.eql(u8, coverage.domain, "orders")) {
            found = coverage;
        }
    }

    const orders = found orelse return error.TestUnexpectedResult;

    try std.testing.expectEqual(@as(u32, 1), orders.translated);
    try std.testing.expectEqual(@as(u32, 2), orders.total);
    try std.testing.expectEqualStrings("Shipped", orders.missing[0].id);
    try std.testing.expectEqualStrings("language_orders_pl", orders.providers[0]);
}

/// `brought` and every text it holds, in `arena`: the plugins' memory goes with their next load.
fn copy_marked(arena: std.mem.Allocator, marked: []const Marked) error{OutOfMemory}![]const Marked {
    std.debug.assert(marked.len <= 1024);

    const copies = try arena.alloc(Marked, marked.len);

    for (marked, copies) |one, *copy| {
        const messages = try arena.alloc([2][]const u8, one.messages.len);

        for (one.messages, messages) |message, *kept| {
            kept.* = .{
                try arena.dupe(u8, message[0]),
                try arena.dupe(u8, message[1]),
            };
        }

        copy.* = .{
            .plugin = try arena.dupe(u8, one.plugin),
            .messages = messages,
        };
    }

    return copies;
}

fn deep_copy(
    arena: std.mem.Allocator,
    brought: []const OwnedTranslation,
) error{OutOfMemory}![]const OwnedTranslation {
    std.debug.assert(brought.len <= 1024);

    const copies = try arena.alloc(OwnedTranslation, brought.len);

    for (brought, copies) |owned, *copy| {
        const translation = owned.translation;

        copy.* = .{
            .plugin = try arena.dupe(u8, owned.plugin),
            .domain = try arena.dupe(u8, owned.domain),
            .translation = .{
                .locale = try arena.dupe(u8, translation.locale),
                .label = try arena.dupe(u8, translation.label),
                .po = try arena.dupe(u8, translation.po),
                .grammar = .{
                    .cases = try words_copy(arena, translation.grammar.cases),
                    .genders = try words_copy(arena, translation.grammar.genders),
                },
            },
        };
    }

    return copies;
}

fn words_copy(
    arena: std.mem.Allocator,
    words: []const @import("../sdk/plugin.zig").Word,
) error{OutOfMemory}![]const @import("../sdk/plugin.zig").Word {
    std.debug.assert(words.len <= 64);

    const copies = try arena.alloc(@import("../sdk/plugin.zig").Word, words.len);

    for (words, copies) |word, *copy| {
        copy.* = .{
            .key = try arena.dupe(u8, word.key),
            .label = try arena.dupe(u8, word.label),
        };
    }

    return copies;
}

test "two plugins' same English, translated differently, each say their own" {
    var languages: Languages = undefined;
    try languages.init(std.testing.allocator);
    defer languages.deinit();

    const brought = [_]OwnedTranslation{ .{
        .plugin = "language_orders_pl",
        .domain = "orders",
        .translation = .{
            .locale = "pl",
            .label = "Polski",
            .po = "msgid \"Default\"\nmsgstr \"Domyślne\"\n",
        },
    }, .{
        .plugin = "language_tax_pl",
        .domain = "tax",
        .translation = .{
            .locale = "pl",
            .label = "Polski",
            .po = "msgid \"Default\"\nmsgstr \"Stawka podstawowa\"\n",
        },
    } };

    try languages.set_installed(&brought, &.{});

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const view = languages.view();
    const orders = try view.say(view.context, arena, "pl", .{
        .domain = "orders",
        .id = "Default",
    });
    const tax = try view.say(view.context, arena, "pl", .{
        .domain = "tax",
        .id = "Default",
    });
    const shipping = try view.say(view.context, arena, "pl", .{
        .domain = "shipping",
        .id = "Default",
    });

    try std.testing.expectEqualStrings("Domyślne", orders);
    try std.testing.expectEqualStrings("Stawka podstawowa", tax);
    // A plugin no translation holds the words of: English, never another plugin's.
    try std.testing.expectEqualStrings("Default", shipping);

    // The same in a render: each view's call stamped with its plugin.
    const page = try translator_of(arena, languages.find("pl").?, "");
    const drawn_orders = try runtime.translate(arena, page, .{
        .domain = "orders",
        .id = "Default",
    });
    const drawn_tax = try runtime.translate(arena, page, .{
        .domain = "tax",
        .id = "Default",
    });

    try std.testing.expectEqualStrings("Domyślne", drawn_orders);
    try std.testing.expectEqualStrings("Stawka podstawowa", drawn_tax);
}
