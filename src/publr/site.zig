//! What plugins add to every page of every app: core's `site.output` contract. Its one part,
//! `pieces`, is handed the facts of a page as Publr builds it (`Page`) and answers the
//! pieces that page carries (`Pieces`): meta tags, links and JSON-LD written before the
//! page's `</head>`, markup before its `</body>`. A provider decides which pages from the
//! facts and answers nothing for the rest. Core writes every enabled provider's pieces, in
//! the administrator's order, so the app's own templates never name them: installing the
//! plugin is enough, and turning it off takes them away when the pages build again.
//!
//! Core writes each piece itself: attributes escaped, a link only to an http(s) address or a
//! path on the site and never a stylesheet, JSON-LD written as JSON from its value, markup
//! through the sanitizer, so no script reaches a page this way. A meta tag another provider
//! gave before (the same `name` or `property`) is left out. The mod `site.pieces` sees the
//! page and every piece before they are written and may change them.
const contract_module = @import("contract.zig");
const Value = @import("free_value.zig").Value;

/// The page being built, as Publr knows it.
pub const Page = struct {
    app: []const u8,
    path: []const u8,
    language: []const u8 = "",
    type: []const u8 = "",
    record: []const u8 = "",
    title: []const u8 = "",
    not_found: bool = false,

    pub const field_docs = .{
        .app = "The app it belongs to (`www`)",
        .path = "Its path in the app, from its root (`/posts/hello`); `/404` for the " ++
            "not-found page",
        .language = "The language it is in (`pl`); empty in the site's main language",
        .type = "The content type of the record it shows, for a page placed under `content/`",
        .record = "The record it shows, by id; empty when it shows none",
        .title = "The title of the record it shows; empty when it shows none",
        .not_found = "It is the app's not-found page",
    };
};

/// `<meta name content>` or `<meta property content>` (Open Graph's `og:title`).
pub const Meta = struct {
    /// `description`, `robots`, `twitter:card`; empty when `property` names it
    name: []const u8 = "",
    /// `og:title`, `og:image`; empty when `name` names it
    property: []const u8 = "",
    content: []const u8,
};

/// `<link rel href>`: an http(s) address or a path on the site, never a stylesheet.
pub const Link = struct {
    /// `canonical`, `alternate`, `icon`, `preconnect`, `manifest`
    rel: []const u8,
    href: []const u8,
    /// The language of what it leads to, for `alternate`
    hreflang: []const u8 = "",
    /// The kind of file it leads to (`application/rss+xml`)
    type: []const u8 = "",
    /// For `icon`: `32x32`
    sizes: []const u8 = "",
};

/// A `data-*` attribute on a script's tag: what the script reads (an account's id).
pub const Data = struct {
    /// After `data-`: lower-case letters, digits and `-` (`pixel-id`)
    name: []const u8,
    value: []const u8,
};

/// One of the provider plugin's own `.site_scripts`, by name, placed on the page. Written
/// only once an administrator approved it as it is; until then it is left out.
pub const ScriptUse = struct {
    /// The script's name in the plugin's `.site_scripts`
    name: []const u8,
    /// Its tag's `data-*` attributes, escaped
    data: []const Data = &.{},
};

/// What a provider puts on one page.
pub const Pieces = struct {
    meta: []const Meta = &.{},
    links: []const Link = &.{},
    json_ld: []const Value = &.{},
    end: []const u8 = "",
    scripts: []const ScriptUse = &.{},

    pub const field_docs = .{
        .meta = "Meta tags, before `</head>`",
        .links = "Links, before `</head>`",
        .json_ld = "Structured data, each written as its own `application/ld+json` script",
        .end = "Markup written before `</body>`, through the sanitizer",
        .scripts = "The plugin's own approved scripts, by name, written after `end`",
    };
};

/// `pieces`: the pieces for one page.
pub const PiecesPart = struct {
    pub const In = Page;
    pub const Out = Pieces;
};

/// The site-output contract, core's.
pub const output = contract_module.define(.{
    .name = "site.output",
    .operations = .{
        .pieces = PiecesPart,
    },
});

/// An approved script placed on the page, as the mod `site.pieces` sees it.
pub const PlacedScript = struct {
    /// The plugin whose script it is
    plugin: []const u8,
    /// Its name in that plugin's `.site_scripts`
    name: []const u8,
};

/// What the mod `site.pieces` is handed: the page, every provider's pieces together, and
/// the approved scripts placed on it. A mod may take scripts out (keep a pixel off
/// `/checkout`), never add one: a script reaches a page only as its own plugin placed it.
pub const Applied = struct {
    page: Page,
    pieces: Pieces,
    scripts: []const PlacedScript = &.{},
};

/// The mod every page's pieces go through before they are written.
pub const mod_name = "site.pieces";
