//! What a `.publr` template is once it has been read: its markup as nodes, its frontmatter
//! and expressions as one JavaScript program. Everything here lives in the app's arena.

const std = @import("std");

/// A `{...}` expression: the index of its function in the template's program.
pub const Expr = struct {
    index: u32,
    /// Written inside an element whose content is only text (`<title>`, `<textarea>`,
    /// `<option>`): an amount there is its text alone, never `<data>`.
    text_only: bool = false,
};

/// `Publr.<build|request>.getEntry(...)` as the template wrote it, when its type is a literal
/// (or the one its place in `content/` names): which records a `[slug]` page is built for, and
/// which one the toolbar edits.
pub const EntryRead = struct {
    type_id: []const u8,
    slug: ?[]const u8 = null,
    /// The type's one (newest) record, read from a template that is no route for it.
    first: bool = false,
    /// Which of the type's records a `[slug]` route has pages for, as a GROQ filter reads it:
    /// `layout != "home"`. Null for all of them.
    where: ?[]const u8 = null,
};

/// What a template reads, as far as its source says: the types named by a literal in its
/// reads, and whether one reads a type no literal names (a computed type, a query).
pub const Reads = struct {
    /// Types whose one record (or the record at the page's slug) it reads.
    entries: []const []const u8 = &.{},
    /// Types it lists.
    lists: []const []const u8 = &.{},
    /// In a helper module: what `getEntry({ type })` reads at the slug of whichever `[slug]`
    /// page calls it.
    at_slug: []const EntryRead = &.{},
    /// A read whose type is not a literal: it may read any type.
    any: bool = false,
};

/// A prop at a component call site: a literal, or an expression whose value it is.
pub const PropArg = struct {
    name: []const u8,
    value: Value,

    pub const Value = union(enum) {
        literal: []const u8,
        expr: Expr,
    };
};

/// What an element's content is set to: markup (sanitized), Markdown (converted, then
/// sanitized), or a script's JSON.
pub const RawKind = enum {
    html,
    markdown,
    json,
};

pub const Node = union(enum) {
    /// Markup, exactly as authored (or collapsed, when the app is minified).
    text: []const u8,
    /// `{expr}`: written as JSX writes a child: text escaped, null, undefined and booleans
    /// as nothing, a list item by item.
    value: Expr,
    /// `set:html={expr}`: written sanitized; `set:markdown={expr}`: converted, then the same;
    /// `set:json={expr}` on a `<script>`: written as JSON a script cannot be closed by.
    raw: Raw,
    /// ` name="..."` from an `={expr}` attribute, as JSX writes one: null, undefined and false
    /// leave it out, true writes it bare, anything else as text, escaped.
    attr: Attr,
    /// An `/_app/...` URL, written under the app's mount with the asset fingerprint.
    asset: []const u8,
    /// The path the project is served under, before a root path a URL attribute was
    /// written with (`href="/posts"`); nothing at the root.
    url_base,
    /// What a media library address a URL attribute was written with (`src="/media/…"`)
    /// goes under: where the site's media is served when a plugin gave that (the mod
    /// `media.base`), else the path the project is served under, never a language's.
    media_base,
    /// A literal `class` attribute's value, written by the names the app's sheet styles it
    /// by (the host's `write_classes`), as it is without one.
    classes: []const u8,
    /// `</head>` is about to be written: the stylesheet, the preloads, the loader.
    head_assets,
    /// `</body>` is about to be written: what plugins add to the end of every page.
    body_end,
    /// `<slot />`: the caller's children, written raw.
    slot,
    /// `<X ... />`: a template embedded here, at this template's time.
    embed: Embed,
    /// `<X ... island />` / `<X ... dynamic />`: a `<publr-island>` placeholder.
    island: Island,
    /// `<X ... />` where X is a PJSX component: a call into its lowered module.
    pjsx: Pjsx,

    pub const Attr = struct {
        name: []const u8,
        expr: Expr,
        /// The element it is on, for a message.
        element: []const u8 = "",
    };
    pub const Raw = struct {
        expr: Expr,
        kind: RawKind,
    };
    pub const Embed = struct {
        callee: u32,
        props: []const PropArg,
        /// The children between the tags, or null when self-closing.
        children: ?[]const Node,
    };
    pub const Island = struct {
        callee: u32,
        /// The fragment's name under /_islands/.
        key: []const u8,
        /// Literal props only: the fragment is built once and shared.
        props: []const PropArg,
        /// Rendered per request (flattened into a live render), else a file.
        dynamic: bool,
        /// The placeholder is the build's own render of the fragment.
        prerender: bool,
        /// Fetched when scrolled near (the default) rather than at once (`eager`).
        deferred: bool,
        /// `dynamic-if="<name>"`: fetched only when the browser's condition of that name
        /// holds (`Publr.islands.condition`); empty for an island fetched on every view.
        condition: []const u8 = "",
        /// `live`: drawn again in the browser the moment what it read changes.
        live: bool = false,
        /// The fallback markup inside the placeholder (empty with `prerender`).
        fallback: []const Node,
    };
    pub const Pjsx = struct {
        component: u32,
        props: []const PropArg,
        children: ?[]const Node,
    };
};

pub const Kind = enum { page, layout, module };

/// One template, with everything the compiler learned about it: the route table, the
/// islands table, and what a page's `<head>` owes it, kept beside the template.
pub const Template = struct {
    /// App-relative path with forward slashes: "content/posts/[slug].publr".
    rel: []const u8,
    source: []const u8,
    kind: Kind,
    /// Where the source came from: the app's files, or an override.
    origin: Origin,
    body: []const Node = &.{},
    /// Compiler-produced bytecode: the frontmatter, then a function per expression, which
    /// share its lexical scope. Null for a template with neither: nothing to run.
    javascript: ?[]const u8 = null,
    javascript_embeds: []const u32 = &.{},
    javascript_modules: []const u32 = &.{},
    /// The record `getEntry` reads, as its source names it.
    entry: ?EntryRead = null,
    /// The types its reads name; what a build records it reading is the dependency itself.
    reads: Reads = .{},
    /// What it does that loads but is likely not meant (an unmarked `Math.random()` in a page
    /// built ahead, a feature on its way out): `apps load` answers with them.
    warnings: []const []const u8 = &.{},
    /// Whether the frontmatter reads `Publr.request` (or the name, or the whole site,
    /// says so): rendered per request, never built.
    dynamic: bool = false,
    /// The name says `.isr`: built on its first visit, not with the site's build; a change to
    /// what it read drops the file, and the next visit builds it again.
    isr: bool = false,
    uses_build: bool = false,
    reads_request: bool = false,
    has_static_islands: bool = false,
    has_dynamic_islands: bool = false,
    has_head: bool = false,
    /// Whether anything rendered inline reads any data, its own or an embedded
    /// template's. False means a pure function of its props.
    reads_data: bool = false,
    /// Whether this template, anything it embeds, or anything an island of its will
    /// bring, renders a PJSX component.
    has_interactive: bool = false,
    /// Every static island key this template places, directly or through anything it
    /// embeds, nested fragments included; sorted.
    static_island_keys: []const []const u8 = &.{},
    /// The static islands whose placeholder is a prerender.
    static_idle_keys: []const []const u8 = &.{},
    /// The dynamic islands, by the tier the loader resolves them in.
    dynamic_eager_keys: []const []const u8 = &.{},
    dynamic_idle_keys: []const []const u8 = &.{},
    /// What the template uses of Publr, as `plugin surface` names it
    /// (`template:Publr.build.getCollection`, `template:set:markdown`): an app's `uses`.
    features: []const []const u8 = &.{},
    /// Every utility class the template's markup names.
    classes: []const []const u8 = &.{},
    compiled: bool = false,
    compiling: bool = false,

    pub const Origin = enum { app, override, added };

    /// Whether this page will render island placeholders, and so needs the loader: a
    /// static island always is one; a dynamic island is one unless the page is live,
    /// which flattens it.
    pub fn page_islands(template: *const Template) bool {
        return template.has_static_islands or
            (template.has_dynamic_islands and !template.dynamic);
    }
};

test "a page needs the island loader for a static island, or a dynamic one when built" {
    const page: Template = .{
        .rel = "content/a.publr",
        .source = "",
        .kind = .page,
        .origin = .app,
    };
    try std.testing.expect(!page.page_islands());

    var with_dynamic = page;
    with_dynamic.has_dynamic_islands = true;
    try std.testing.expect(with_dynamic.page_islands());

    with_dynamic.dynamic = true;
    try std.testing.expect(!with_dynamic.page_islands());
}
