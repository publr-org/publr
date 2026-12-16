//! A translation plugin: one language of one plugin's words, `language_<translates>_<locale>`
//! (`language_orders_pl`; core's words are the plugin `publr`, `language_publr_pl`). Its
//! manifest says what it translates (`.translates`, `.locale`), it brings one PO file and
//! nothing else, and it requires the plugin it translates (any version) and, for any plugin
//! but core, core's translation into its language, which carries the language's grammar.
//! The build checks a compiled-in one here; the install checks an installed one's manifest.
const std = @import("std");
const Manifest = @import("../../publr/plugin/define.zig").Manifest;
const sandboxed_plugin = @import("../../model/sandboxed_plugin.zig");

/// Core's words, as a translation plugin names them.
pub const core = "publr";
pub const prefix = "language_";
/// `pl`, `pt-br`, `zh-hant-tw`.
pub const locale_len_max: u32 = 16;
/// The longest name a translation plugin takes: a plugin's name past `language_` and its
/// locale, which leaves the plugin it translates at most this.
pub const name_len_max: u32 = @import("../plugin.zig").name_len_max;

/// Whether `locale` is a language code as a translation plugin names one: lowercase letters
/// and digits, parts joined by `-`, the first two or three letters.
pub fn valid_locale(locale: []const u8) bool {
    std.debug.assert(locale_len_max >= 2);

    if (locale.len < 2 or locale.len > locale_len_max) {
        return false;
    }

    var part: u32 = 0;
    var first = true;

    for (locale) |char| {
        if (char == '-') {
            if (part == 0 or (first and part > 3)) {
                return false;
            }

            first = false;
            part = 0;
            continue;
        }

        const letter = char >= 'a' and char <= 'z';
        const digit = char >= '0' and char <= '9';

        if (!letter and !(digit and !first)) {
            return false;
        }

        part += 1;
    }

    return part > 0 and !(first and (part < 2 or part > 3));
}

/// The name a translation of `translates` into `locale` takes, in `buffer`: `language_`,
/// the plugin, `_`, the locale with `-` as `_`. Null when it would not fit a plugin's name.
pub fn name_of(buffer: []u8, translates: []const u8, locale: []const u8) ?[]const u8 {
    std.debug.assert(buffer.len >= name_len_max);

    const len = prefix.len + translates.len + 1 + locale.len;

    if (translates.len == 0 or locale.len == 0 or len > name_len_max) {
        return null;
    }

    @memcpy(buffer[0..prefix.len], prefix);
    @memcpy(buffer[prefix.len..][0..translates.len], translates);
    buffer[prefix.len + translates.len] = '_';

    const tail = buffer[prefix.len + translates.len + 1 ..][0..locale.len];

    for (locale, tail) |char, *slot| {
        slot.* = if (char == '-') '_' else char;
    }

    return buffer[0..len];
}

/// Whether `name` is the name a translation of `translates` into `locale` takes.
pub fn named(name: []const u8, translates: []const u8, locale: []const u8) bool {
    var buffer: [name_len_max]u8 = undefined;
    const expected = name_of(&buffer, translates, locale) orelse return false;

    return std.mem.eql(u8, name, expected);
}

/// What a translation plugin requires, by name and any version: the plugin it translates,
/// and core's translation into its language unless it is that.
pub fn requires(comptime translates: []const u8, comptime locale: []const u8) []const []const u8 {
    comptime {
        std.debug.assert(translates.len > 0);

        if (std.mem.eql(u8, translates, core)) {
            return &.{};
        }

        var buffer: [name_len_max]u8 = undefined;
        const language = name_of(&buffer, core, locale).?;
        const kept = language[0..language.len].*;

        return &.{ translates, &kept };
    }
}

/// A compiled-in plugin's manifest and options as a translation plugin's are, or a regular
/// plugin's without a translation: a compile error naming what is wrong.
pub fn check(comptime manifest: Manifest, comptime Options: type) void {
    comptime {
        if (options_problem(manifest, Options)) |found| {
            @compileError("plugin " ++ manifest.name ++ ": " ++ found);
        }
    }
}

/// What is wrong with a compiled-in plugin's manifest and options, as `check` says it; null
/// when nothing is.
pub fn options_problem(comptime manifest: Manifest, comptime Options: type) ?[]const u8 {
    comptime {
        std.debug.assert(manifest.name.len > 0);

        if (manifest.translates.len == 0) {
            if (manifest.locale.len > 0) {
                return "`.locale` belongs to a translation plugin, with `.translates`";
            }

            if (@hasField(Options, "translations")) {
                return "a plugin ships its words in English and its `i18n/" ++ manifest.name ++
                    ".pot`, never a translation: each language is a translation plugin of " ++
                    "its own, `language_" ++ manifest.name ++ "_<locale>`, with " ++
                    "`.translates = \"" ++ manifest.name ++ "\"`";
            }

            return null;
        }

        if (!valid_locale(manifest.locale)) {
            return "`.locale` is a language code in lowercase: `pl`, `pt-br`";
        }

        var buffer: [name_len_max]u8 = undefined;
        const expected = name_of(&buffer, manifest.translates, manifest.locale) orelse
            return "`language_" ++ manifest.translates ++ "_<locale>` is longer than a " ++
                "plugin's name";

        if (!std.mem.eql(u8, manifest.name, expected)) {
            return "a translation of " ++ manifest.translates ++ " into " ++ manifest.locale ++
                " is named " ++ expected;
        }

        for (std.meta.fieldNames(Options)) |option| {
            if (!std.mem.eql(u8, option, "translations")) {
                return "a translation plugin brings only its `.translations`, not `." ++
                    option ++ "`";
            }
        }

        if (!@hasField(Options, "translations")) {
            return "a translation plugin brings its PO file in `.translations`";
        }

        return null;
    }
}

const Translation = @import("../../publr/plugin/translation.zig").Translation;

/// The one translation a translation plugin brings, checked against its manifest: a
/// compile error naming what is wrong.
pub fn check_translations(comptime manifest: anytype, comptime brought: []const Translation) void {
    comptime {
        if (translations_problem(manifest, brought)) |found| {
            @compileError("plugin " ++ manifest.name ++ ": " ++ found);
        }
    }
}

/// What is wrong with the translations a translation plugin brings; null when nothing is.
pub fn translations_problem(
    comptime manifest: anytype,
    comptime brought: []const Translation,
) ?[]const u8 {
    comptime {
        std.debug.assert(manifest.translates.len > 0);

        if (brought.len != 1) {
            return "a translation plugin brings one PO file";
        }

        if (!std.mem.eql(u8, brought[0].locale, manifest.locale)) {
            return "its PO file is in " ++ brought[0].locale ++ ", its `.locale` " ++
                manifest.locale;
        }

        const grammar = brought[0].grammar;
        const declines = grammar.cases.len > 0 or grammar.genders.len > 0;

        if (declines and !std.mem.eql(u8, manifest.translates, core)) {
            return "the language's grammar is core's translation's, `language_publr_" ++
                manifest.locale ++ "`, never a plugin's";
        }

        return null;
    }
}

/// What is wrong with an installed plugin's manifest as a translation plugin's, or a
/// regular plugin's carrying translations (`translated`, read from its module); null when
/// nothing is.
pub fn problem(manifest: *const sandboxed_plugin.Manifest, translated: bool) ?[]const u8 {
    std.debug.assert(manifest.name.len > 0);

    if (manifest.translates.len == 0) {
        if (manifest.locale.len > 0) {
            return "it names a `.locale` without `.translates`";
        }

        if (translated) {
            return "it brings translations: a plugin ships its words in English and its " ++
                "`.pot`, and each language is a translation plugin of its own";
        }

        return null;
    }

    if (!valid_locale(manifest.locale)) {
        return "its `.locale` is not a language code in lowercase";
    }

    if (!named(manifest.name, manifest.translates, manifest.locale)) {
        return "a translation plugin is named `language_<translates>_<locale>`";
    }

    if (!translated) {
        return "a translation plugin brings its PO file";
    }

    if (holds_more(manifest)) {
        return "a translation plugin brings only its PO file: no operations, records, " ++
            "roles, hooks, routes, pages, secrets or permissions";
    }

    if (!requires_only_its_own(manifest)) {
        return "a translation plugin requires only the plugin it translates and core's " ++
            "translation into its language";
    }

    return null;
}

fn holds_more(manifest: *const sandboxed_plugin.Manifest) bool {
    std.debug.assert(manifest.translates.len > 0);

    const lists = [_]usize{
        manifest.operations.len,          manifest.hooks.len,
        manifest.jobs.len,                manifest.webhooks.len,
        manifest.location_rules.len,      manifest.field_kinds.len,
        manifest.permissions.len,         manifest.secrets.len,
        manifest.content_types.len,       manifest.taxonomies.len,
        manifest.register_taxonomies.len, manifest.custom_fields.len,
        manifest.roles.len,               manifest.user_types.len,
        manifest.statuses.len,            manifest.internal_records.len,
        manifest.remotes.len,             manifest.events.len,
        manifest.compatible_with.len,     manifest.providers.len,
        manifest.contracts.len,           manifest.pages.len,
        manifest.menu.len,                manifest.icons.len,
        manifest.panels.len,              manifest.columns.len,
        manifest.row_actions.len,         manifest.queries.len,
        manifest.dimensions.len,          manifest.onboarding.len,
    };

    for (lists) |len| {
        if (len > 0) {
            return true;
        }
    }

    return manifest.ledger != null;
}

/// Whether its `depends_on` names exactly what a translation plugin requires.
fn requires_only_its_own(manifest: *const sandboxed_plugin.Manifest) bool {
    std.debug.assert(manifest.translates.len > 0);

    const range = @import("../../model/version_range.zig");
    var buffer: [name_len_max]u8 = undefined;
    const to_core = std.mem.eql(u8, manifest.translates, core);
    const language = name_of(&buffer, core, manifest.locale) orelse return false;
    const wanted: u32 = if (to_core) 0 else 2;

    if (manifest.depends_on.len != wanted) {
        return false;
    }

    for (manifest.depends_on) |text| {
        const name = range.parse(text).name;
        const known = std.mem.eql(u8, name, manifest.translates) or
            std.mem.eql(u8, name, language);

        if (!known) {
            return false;
        }
    }

    return true;
}

test "a translation plugin's name: language_, the plugin, the locale with - as _" {
    var buffer: [name_len_max]u8 = undefined;

    try std.testing.expectEqualStrings("language_orders_pl", name_of(&buffer, "orders", "pl").?);
    try std.testing.expectEqualStrings(
        "language_email_ses_pt_br",
        name_of(&buffer, "email_ses", "pt-br").?,
    );
    try std.testing.expect(named("language_tax_pl_pl", "tax_pl", "pl"));
    try std.testing.expect(!named("language_pl", "publr", "pl"));
    try std.testing.expect(valid_locale("pl"));
    try std.testing.expect(valid_locale("pt-br"));
    try std.testing.expect(valid_locale("zh-hant-tw"));
    try std.testing.expect(!valid_locale("PL"));
    try std.testing.expect(!valid_locale("p"));
    try std.testing.expect(!valid_locale("pl_pl"));
    try std.testing.expect(!valid_locale("pl-"));

    const long: [60]u8 = @splat('a');

    try std.testing.expect(name_of(&buffer, &long, "pl") == null);
}

test "a translation plugin requires what it translates and core's translation" {
    const orders = comptime requires("orders", "pt-br");

    try std.testing.expectEqual(@as(usize, 2), orders.len);
    try std.testing.expectEqualStrings("orders", orders[0]);
    try std.testing.expectEqualStrings("language_publr_pt_br", orders[1]);
    try std.testing.expectEqual(@as(usize, 0), (comptime requires("publr", "pl")).len);
}

test "an installed translation plugin: its name, nothing else, what it requires" {
    var manifest: sandboxed_plugin.Manifest = .{
        .name = "language_orders_pl",
        .version = "0.1.0",
        .summary = "Polski",
        .translates = "orders",
        .locale = "pl",
        .depends_on = &.{ "orders", "language_publr_pl" },
    };

    try std.testing.expect(problem(&manifest, true) == null);
    try std.testing.expect(problem(&manifest, false) != null);

    manifest.name = "language_pl";
    try std.testing.expect(problem(&manifest, true) != null);

    manifest.name = "language_orders_pl";
    manifest.secrets = &.{.{
        .name = "LANGUAGE_ORDERS_PL_KEY",
        .label = "Key",
    }};
    try std.testing.expect(problem(&manifest, true) != null);

    manifest.secrets = &.{};
    manifest.depends_on = &.{"orders"};
    try std.testing.expect(problem(&manifest, true) != null);

    const regular: sandboxed_plugin.Manifest = .{
        .name = "orders",
        .version = "0.1.0",
        .summary = "Orders",
    };

    try std.testing.expect(problem(&regular, false) == null);
    try std.testing.expect(problem(&regular, true) != null);
}

test "the build refuses a bad name, more than a PO file, and a regular plugin's translation" {
    const Only = struct {
        translations: []const Translation,
    };
    const More = struct {
        translations: []const Translation,
        operations: []const type,
    };
    const Plain = struct {
        operations: []const type,
    };
    const good: Manifest = .{
        .name = "language_orders_pl",
        .version = "0.1.0",
        .translates = "orders",
        .locale = "pl",
    };
    const misnamed: Manifest = .{
        .name = "polish_orders",
        .version = "0.1.0",
        .translates = "orders",
        .locale = "pl",
    };
    const regular: Manifest = .{
        .name = "orders",
        .version = "0.1.0",
    };

    try std.testing.expect(comptime options_problem(good, Only) == null);
    try std.testing.expect(comptime options_problem(misnamed, Only) != null);
    try std.testing.expect(comptime options_problem(good, More) != null);
    try std.testing.expect(comptime options_problem(regular, Only) != null);
    try std.testing.expect(comptime options_problem(regular, Plain) == null);

    const polish = [_]Translation{.{
        .locale = "pl",
        .label = "Polski",
        .po = "",
    }};
    const declined = [_]Translation{.{
        .locale = "pl",
        .label = "Polski",
        .po = "",
        .grammar = .{
            .genders = &.{.{
                .key = "feminine",
                .label = "Żeński",
            }},
        },
    }};

    try std.testing.expect(comptime translations_problem(good, &polish) == null);
    try std.testing.expect(comptime translations_problem(good, &declined) != null);
    try std.testing.expect(comptime translations_problem(good, &.{}) != null);
}
