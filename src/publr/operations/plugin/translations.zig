//! A site's plugins in its languages: which translation plugins each plugin has
//! (`plugin.translations`), and installing a language's for every plugin at once
//! (`plugin.install_language`) from the marketplace's index for that language.
const operation = @import("../../operation.zig");
const Mode = @import("../../model/plugin.zig").Mode;

/// A plugin (or `publr`, core's words) and the languages it has a translation plugin for.
pub const Translated = struct {
    name: []const u8,
    /// Its name for people: `Orders`; `Publr` for core's words.
    label: []const u8,
    /// The locales its translation plugins are in, as they name them: `pl`, `pt-br`.
    locales: []const []const u8 = &.{},
};

/// A translation plugin on the site.
pub const Pack = struct {
    name: []const u8,
    version: []const u8,
    mode: Mode,
    /// Always, for a built-in one.
    enabled: bool,
    /// Its module is not here, so it does not run.
    module_missing: bool = false,
};

/// A language the site has, an admin language or a content language, and how many of its
/// plugins have no translation into it.
pub const Language = struct {
    locale: []const u8,
    label: []const u8,
    /// The plugins (`publr` for core's words) with no translation into it, by name.
    lacking: []const []const u8 = &.{},
};

pub const Translations = struct {
    pub const name = "plugin.translations";
    pub const description = "List the site's plugins and the languages each is translated into";
    pub const details =
        \\Administrators only. Core's words (`publr`) first, then every plugin, built-in and
        \\installed, each with the languages its translation plugins (`language_<plugin>_
        \\<locale>`) are in; translation plugins themselves are not listed as plugins. Then
        \\the site's languages (each admin language and each content language other than
        \\English), each with the plugins it has no translation for. Then the translation
        \\plugins themselves (`packs`), which `plugin list` leaves out. Reads only this site:
        \\what the marketplace has is learned by installing (`plugin install_language`).
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {};
    pub const Out = struct {
        plugins: []const Translated,
        languages: []const Language,
        packs: []const Pack = &.{},
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .plugins = &.{.{
            .name = "orders",
            .label = "Orders",
            .locales = &.{"pl"},
        }},
        .languages = &.{.{
            .locale = "pl",
            .label = "Polski",
        }},
        .packs = &.{.{
            .name = "language_publr_pl",
            .version = "0.1.0",
            .mode = .sandboxed,
            .enabled = true,
        }},
    };
    pub const field_docs: operation.Docs(In) = .{};
    pub const output_docs: operation.Docs(Out) = .{
        .plugins = "Core's words (`publr`), then each plugin, with the locales it is in",
        .languages = "The site's languages, each with the plugins it has no translation for",
        .packs = "The translation plugins: built-in ones, then installed ones by name",
    };
};

pub const InstallLanguage = struct {
    pub const name = "plugin.install_language";
    pub const description = "Install a language's translation plugins for every plugin here";
    pub const details =
        \\Administrators only. Answers at once with an id, `job answer` reading how it went.
        \\In the background, the marketplace's index for the language
        \\(`translations/<locale>.json`) is read, and for core's words and every plugin here
        \\without a translation into it, the one the index has is installed and enabled, core's
        \\first. The answer lists what was installed (`names`) and the plugins the index has
        \\none for (`lacking`). Fails `InvalidLocale` for a locale that is not a lowercase
        \\language code.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        locale: []const u8,
    };
    pub const Out = struct {
        /// What `job.answer` reads: `{ names, lacking }`.
        asked: []const u8,
    };
    /// What the work answers.
    pub const Installed = struct {
        names: []const []const u8 = &.{},
        lacking: []const []const u8 = &.{},
    };
    pub const example: In = .{
        .locale = "pl",
    };
    pub const example_out: Out = .{
        .asked = "6a1f0c2e9b3d4a5f60718293",
    };
    pub const field_docs: operation.Docs(In) = .{
        .locale = "The language, as a translation plugin names it: `pl`, `pt-br`",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .asked = "For `job answer`: `{ names, lacking }`, the translation plugins installed " ++
            "and the plugins the marketplace has none for",
    };
};
