//! What a template's frontmatter reads: the Publr API (`Publr.build.*`, `Publr.request.*`)
//! over the record operations, dispatched anonymously so a template can only ever see live
//! records of public types. Every read is written down in `Deps` when a build asks for it.

const Json = @import("../../publr/operation.zig").Json;
const route_records = @import("route_records.zig");
const std = @import("std");
const site_dimensions = @import("../../operations/dimensions.zig");
const jit = @import("publr_jit");
const template_render = @import("../../template/render.zig");
const sdk = @import("../../sdk.zig");
const registry = @import("../../server/registry.zig");
const identity_module = @import("../rest/identity.zig");
const media_base_module = @import("../../sdk/media_base.zig");
const user_types = @import("../../sdk/user_types.zig");
const model_dimension = @import("../../model/dimension.zig");
const access_model = @import("../../model/access.zig");
const record_operations = @import("../../operations/record.zig");
const term_operations = @import("../../operations/term.zig");
const user_operations = @import("../../operations/user.zig");
const http = @import("../../lib/http.zig");
const changes = @import("../../operations/project/changes.zig");
const engine = @import("../../template.zig");
const Project = @import("../../server/project.zig").Project;
const App = @import("state.zig").App;
const model_app = @import("../../model/app.zig");
const Kind = @import("../../model.zig").content_type.Kind;

pub const Error = error{EntryNotFound};
pub const query_limit_default: u32 = 50;
pub const query_limit_max = record_operations.list_max;
/// How many targets one reference field is followed to.
pub const references_max: u32 = record_operations.list_max;
/// A Caraway-sized page reads some 500 records (a header and footer of navigation
/// records, sections, blocks, settings); the budget leaves room for a product grid of
/// collections.
pub const keys_max: u32 = 16384;
pub const template_key_prefix = "template:";
/// What a preview's page does for the window around it (`preview.js`): tells the tab where
/// it is, so the tab's address follows the frame, and lets a review mark what changed on it.
/// Links stay plain links.
pub const preview_report = "<script>" ++ @embedFile("preview.js") ++ "</script>";
pub const asset_key_prefix = "asset:";
pub const islands_prefix = "/_islands/";
/// Where an app's generated assets are, under its mount: `/_app/islands.js`.
pub const assets_prefix = "/_app/";
/// The app's compiled stylesheet, among its assets.
pub const stylesheet = engine.compile.stylesheet;

/// What a dynamic island read, and the index's revision before it read it: a page watching
/// it is told when any of it changes after that revision.
pub const Watched = struct {
    deps: Deps,
    revision: u64,
    /// A `call` in it waits for a job's answer: the page watches it until that comes, even
    /// without `live`.
    waiting: bool = false,
};

/// What a render read, as the index's keys. Bounded: a render past `keys_max` distinct
/// reads marks the set incomplete; callers must not certify it as fresh.
pub const Deps = struct {
    arena: std.mem.Allocator,
    /// The app the render is for: its templates and its assets are its own keys.
    app: []const u8,
    keys: std.ArrayList([]const u8) = .empty,
    /// The keys, for a constant-time "seen already".
    seen: std.StringHashMapUnmanaged(void) = .empty,
    complete: bool = true,

    pub fn checked(deps: *Deps) error{IncompleteDependencies}![]const []const u8 {
        std.debug.assert(deps.keys.items.len <= keys_max);

        if (!deps.complete) {
            return error.IncompleteDependencies;
        }

        return deps.keys.items;
    }

    pub fn record_entry(deps: *Deps, id: []const u8) void {
        std.debug.assert(id.len > 0);
        std.debug.assert(deps.keys.items.len <= keys_max);

        var buffer: [changes.key_len_max]u8 = undefined;
        const key = changes.record_key(&buffer, id) catch {
            deps.complete = false;
            return;
        };

        deps.add(key);
    }

    /// A key a render read that is not a record or a type: `setting:currencies`.
    pub fn record_key(deps: *Deps, key: []const u8) void {
        std.debug.assert(key.len > 0);
        std.debug.assert(key.len <= changes.key_len_max);

        deps.add(key);
    }

    /// Where the reads of the SDK calls a render makes write their keys: plugins' code
    /// reading on the page's way, besides the template's own reads.
    pub fn reads(deps: *Deps) sdk.Reads {
        std.debug.assert(deps.app.len > 0);
        std.debug.assert(deps.keys.items.len <= keys_max);

        return .{
            .context = deps,
            .read = read,
        };
    }

    fn read(context: *anyopaque, key: []const u8) void {
        const deps: *Deps = @ptrCast(@alignCast(context));

        std.debug.assert(key.len > 0);
        std.debug.assert(deps.keys.items.len <= keys_max);

        if (key.len > changes.key_len_max) {
            deps.complete = false;
            return;
        }

        deps.add(key);
    }

    /// `reads`, for a render drawn for nobody: every key but the reader's.
    pub fn reads_for_nobody(deps: *Deps) sdk.Reads {
        std.debug.assert(deps.app.len > 0);
        std.debug.assert(deps.keys.items.len <= keys_max);

        return .{
            .context = deps,
            .read = read_for_nobody,
        };
    }

    fn read_for_nobody(context: *anyopaque, key: []const u8) void {
        std.debug.assert(key.len > 0);
        std.debug.assert(access_model.reader_key.len > 0);

        if (std.mem.eql(u8, key, access_model.reader_key)) {
            return;
        }

        read(context, key);
    }

    pub fn record_type(deps: *Deps, handle: []const u8) void {
        std.debug.assert(handle.len > 0);
        std.debug.assert(deps.keys.items.len <= keys_max);

        var buffer: [changes.key_len_max]u8 = undefined;
        const key = changes.type_key(&buffer, handle) catch {
            deps.complete = false;
            return;
        };

        deps.add(key);
        deps.add(changes.all_records_key);
    }

    /// `template:<app>/<path>`; a template imported from outside the app is keyed by the
    /// folder it lives in, `../shared/nav.publr` as `template:shared/nav.publr`.
    pub fn record_template(deps: *Deps, rel: []const u8) void {
        std.debug.assert(rel.len > 0);
        std.debug.assert(deps.keys.items.len <= keys_max);

        const outside = std.mem.startsWith(u8, rel, engine.imports.outside_prefix);
        const key = if (outside)
            std.fmt.allocPrint(deps.arena, "{s}{s}", .{
                template_key_prefix,
                rel[engine.imports.outside_prefix.len..],
            })
        else
            std.fmt.allocPrint(deps.arena, "{s}{s}/{s}", .{ template_key_prefix, deps.app, rel });
        const recorded = key catch {
            deps.complete = false;
            return;
        };

        deps.add(recorded);
    }

    pub fn record_asset(deps: *Deps) void {
        std.debug.assert(deps.app.len > 0);
        std.debug.assert(deps.keys.items.len <= keys_max);

        const prefix = asset_key_prefix;
        const key = std.fmt.allocPrint(deps.arena, "{s}{s}", .{ prefix, deps.app }) catch {
            deps.complete = false;
            return;
        };

        deps.add(key);
    }

    fn add(deps: *Deps, key: []const u8) void {
        std.debug.assert(key.len > 0);
        std.debug.assert(deps.keys.items.len <= keys_max);

        if (deps.seen.contains(key)) {
            return;
        }

        if (deps.keys.items.len == keys_max) {
            deps.complete = false;
            return;
        }

        const owned = deps.arena.dupe(u8, key) catch {
            deps.complete = false;
            return;
        };

        deps.keys.append(deps.arena, owned) catch {
            deps.complete = false;
            return;
        };
        deps.seen.put(deps.arena, owned, {}) catch {
            deps.complete = false;
            return;
        };

        std.debug.assert(deps.seen.count() == deps.keys.items.len);
    }
};

/// What one render has loaded already, by record id: a settings record that fifty blocks
/// point at is read once. One per page or fragment render, in its arena.
pub const Memo = struct {
    entries: std.StringHashMapUnmanaged(Context.Entry) = .empty,
    /// Each type's fields, read once when a template prints a field of a plugin's kind.
    fields: std.StringHashMapUnmanaged([]const model_field.Def) = .empty,
    /// Where a plugin has media addresses start (`Context.media_origin`), read once a render.
    media_origin: ?[]const u8 = null,
    /// The keys plugins said the reader holds, asked once a render.
    held: sdk.HeldKeys = .{},
    /// What plugins add to the page (`site_output.zig`), asked once a render.
    site_output: ?@import("../../sdk/site_output.zig").Output = null,
    /// The page's record is one its route has a page for (`Context.refuse_left_out`).
    route_shows: bool = false,
};

const model_field = @import("../../model/field.zig");
const model_kinds = @import("../../model/kinds.zig");
const content_type = @import("../../operations/content_type.zig");

/// Whether any kind the project knows reads through a plugin's `.text`.
fn kinds_with_text(known: []const model_kinds.Kind) bool {
    std.debug.assert(known.len > 0);

    for (known) |kind| {
        if (kind.text != null) {
            return true;
        }
    }

    return false;
}

pub const Params = struct {
    slug: ?[]const u8 = null,
};

pub const Context = struct {
    /// A published record as templates read it: `post.title`, `post.slug ?? ""`,
    /// `post.data.body`.
    pub const Entry = struct {
        id: []const u8,
        /// The type's handle.
        type: []const u8,
        slug: ?[]const u8,
        title: []const u8,
        created_at: []const u8,
        updated_at: []const u8,
        data: Data,
        /// A reference to a record this reader may not read here: no id, title or field,
        /// only its type and why (`access`, `not_shared`, `deleted`).
        restricted: bool = false,
        reason: []const u8 = "",
        /// What to show in its place for `sign_in` and `access`: the type's own words, else
        /// the default.
        message: []const u8 = "",
        /// A term's parent term's id, when this reader reads that term too; null at the root
        /// (and under a term the reader does not read), and for a record.
        parent: ?[]const u8 = null,
        /// What `call` came back with: `pending` (a job asked, not answered yet), `answered`
        /// or `failed`; empty for a record.
        state: []const u8 = "",
        /// Why a `call` failed, as `error` reads it; empty otherwise.
        failure: []const u8 = "",
    };

    /// The record's document: a field's value as text, or null when it is not a scalar.
    pub const Data = struct {
        arena: std.mem.Allocator,
        document: std.json.Value,
        /// The record's render and type, where its fields of a plugin's kind read through
        /// the kind's `.text`; none for a call's answer or a repeater's row.
        owner: ?*const Context = null,
        type: []const u8 = "",

        pub fn javascript_value(data: Data, _: std.mem.Allocator) !std.json.Value {
            std.debug.assert(data.document == .object);
            return data.document;
        }

        /// The currencies a money field holds amounts in, in its order; none when it is
        /// empty or not a money field.
        pub fn getCurrencies(data: Data, key: []const u8) []const []const u8 {
            std.debug.assert(key.len > 0);
            std.debug.assert(data.document == .object);

            const field = data.document.object.get(key) orelse return &.{};

            return if (field == .object) field.object.keys() else &.{};
        }

        /// A money field's amount in one currency, in minor units.
        pub fn getAmount(data: Data, key: []const u8, currency: []const u8) ?i64 {
            std.debug.assert(key.len > 0);
            std.debug.assert(data.document == .object);

            const field = data.document.object.get(key) orelse return null;

            if (field != .object) {
                return null;
            }

            const amount = field.object.get(currency) orelse return null;

            return if (amount == .integer) amount.integer else null;
        }

        pub fn getText(data: Data, key: []const u8) ?[]const u8 {
            std.debug.assert(key.len > 0);
            std.debug.assert(data.document == .object);

            const value = data.document.object.get(key) orelse return null;

            if (data.getKindText(key)) |text| {
                return text;
            }

            return switch (value) {
                .string => |text| text,
                .integer => |number| std.fmt.allocPrint(data.arena, "{d}", .{number}) catch null,
                .float => |number| std.fmt.allocPrint(data.arena, "{d}", .{number}) catch null,
                .bool => |flag| if (flag) "true" else "false",
                else => null,
            };
        }

        /// A field of a plugin's kind as the kind's `.text`; null for any other field.
        pub fn getKindText(data: Data, key: []const u8) ?[]const u8 {
            std.debug.assert(key.len > 0);
            std.debug.assert(data.document == .object);

            const value = data.document.object.get(key) orelse return null;
            const owner = data.owner orelse return null;
            const project = owner.sdk_context();

            if (!kinds_with_text(registry.kinds(&project))) {
                return null;
            }

            return owner.kind_text(data.type, key, value);
        }

        /// A reference field's targets: one id, or a list of ids in the order stored, up
        /// to `references_max`; any other value points at nothing.
        pub fn getIds(data: Data, arena: std.mem.Allocator, key: []const u8) ![]const []const u8 {
            std.debug.assert(key.len > 0);
            std.debug.assert(data.document == .object);

            const value = data.document.object.get(key) orelse return &.{};

            switch (value) {
                .string => |id| {
                    const one = try arena.alloc([]const u8, 1);
                    one[0] = id;

                    return one;
                },
                .array => |items| {
                    var ids: std.ArrayList([]const u8) = .empty;

                    for (items.items) |item| {
                        if (item == .string and ids.items.len < references_max) {
                            try ids.append(arena, item.string);
                        }
                    }

                    return ids.items;
                },
                else => return &.{},
            }
        }

        /// A repeater's rows as entries with no identity: `row.data.label` reads a row's
        /// field, and `getReferences(row, 'field')` follows one. Up to `references_max` rows.
        pub fn getItems(data: Data, arena: std.mem.Allocator, key: []const u8) ![]const Entry {
            std.debug.assert(key.len > 0);
            std.debug.assert(data.document == .object);

            const value = data.document.object.get(key) orelse return &.{};

            if (value != .array) {
                return &.{};
            }

            var items: std.ArrayList(Entry) = .empty;

            for (value.array.items) |item| {
                if (item != .object or items.items.len == references_max) {
                    continue;
                }

                try items.append(arena, .{
                    .id = "",
                    .type = "",
                    .slug = null,
                    .title = "",
                    .created_at = "",
                    .updated_at = "",
                    .data = .{
                        .arena = data.arena,
                        .document = item,
                    },
                });
            }

            return items.items;
        }
    };

    pub const QueryOptions = struct {
        limit: ?u32 = null,
        offset: ?u32 = null,
    };

    /// `Publr.request.session`: who is signed in. `email` is null for a visitor.
    pub const Session = struct {
        email: ?[]const u8 = null,
    };

    arena: std.mem.Allocator,
    project: *const Project,
    app: *const App,
    /// The live request, or null during the static build.
    request: ?*http.Request = null,
    params: Params = .{},
    /// Set by the static build to learn what the page read.
    deps: ?*Deps = null,
    /// A dynamic island's prerender, drawn for nobody: what it reads is the same for every
    /// reader, so its reads never make the page around it one drawn per visitor.
    for_nobody: bool = false,
    /// A dynamic island learning what it read, for a page watching it (`live`): its
    /// `deps` are these.
    watched: ?*Watched = null,
    /// The render's loaded entries; null reads every reference afresh.
    memo: ?*Memo = null,
    /// A per-request render (a live page, a dynamic fragment): dynamic islands flatten.
    live: bool = false,
    /// The visitor's id (`visitor.zig`) on a per-request render; empty in a build.
    visitor_id: []const u8 = "",
    /// Who the records are read as in a per-request render (`visitor`); anything else is
    /// shared by every visitor and reads as nobody.
    caller: sdk.Caller = .anonymous,
    /// The page being rendered, for what its `<head>` owes it; null for a fragment.
    page: ?*const engine.Template = null,
    /// Where a live page's `Publr.request.redirect()` sends the visitor; null where no
    /// redirect can be answered (a build, a fragment).
    redirect_to: ?*?[]const u8 = null,
    /// The entry a `[slug]` page shows, given rather than read: a record's edit copy, or a
    /// new one's stand-in, drawn by the admin's editor (`pages.render_shown`).
    shown: ?Entry = null,
    /// An admin's preview (`/admin/preview`): the page alone, without the toolbar, which would
    /// frame it again by its address and lose what was posted.
    preview: bool = false,
    /// A preview viewed as someone else: see `sdk.Ctx.view_as`.
    view_as: ?@import("../../model/access.zig").Reader = null,
    /// Where the page's own addresses start in a preview (`/admin/preview/<pass>/site`), so
    /// every link it draws stays in the preview; null outside one.
    preview_base: ?[]const u8 = null,
    /// The language the page is in: its documents read in it, its root paths under its
    /// address (`/pl`), its `<html lang>`.
    place: model_dimension.Place = .{},
    /// The route the page answers, for its address in the other languages; null for a
    /// fragment or a page drawn outside a route.
    route: ?*const engine.Route = null,

    /// A dynamic island's prerender pass: no request, not live, a visitor nobody knows.
    pub fn prerender(ctx: *const Context) Context {
        std.debug.assert(!ctx.live or ctx.request != null);
        std.debug.assert(ctx.app.pages().templates.len > 0);

        return .{
            .arena = ctx.arena,
            .project = ctx.project,
            .app = ctx.app,
            .params = ctx.params,
            .shown = ctx.shown,
            .preview = ctx.preview,
            .preview_base = ctx.preview_base,
            .place = ctx.place,
            .caller = if (ctx.preview) ctx.caller else .anonymous,
            .deps = ctx.deps,
            .for_nobody = !ctx.preview,
            .memo = ctx.memo,
        };
    }

    /// Where the SDK calls of this render write the keys they read; null when nothing learns.
    pub fn reads(ctx: *const Context) ?sdk.Reads {
        std.debug.assert(!ctx.for_nobody or !ctx.preview);
        std.debug.assert(ctx.app.pages().templates.len > 0);

        const deps = ctx.deps orelse return null;

        return if (ctx.for_nobody) deps.reads_for_nobody() else deps.reads();
    }

    /// A static island's prerender pass: the same minus `deps`, so what it is placed in (a
    /// page, another island's fragment or its prerender) does not subscribe to what the
    /// island reads.
    pub fn stale(ctx: *const Context) Context {
        std.debug.assert(ctx.app.pages().templates.len > 0);
        std.debug.assert(!ctx.live or ctx.request != null);

        return .{
            .arena = ctx.arena,
            .project = ctx.project,
            .app = ctx.app,
            .params = ctx.params,
            .shown = ctx.shown,
            .preview = ctx.preview,
            .preview_base = ctx.preview_base,
            .place = ctx.place,
            .caller = if (ctx.preview) ctx.caller else .anonymous,
            .memo = ctx.memo,
        };
    }

    /// Everything a page's `<head>` owes it, written where the app closes the head: the
    /// stylesheet inline, the client half when the page will hold an interactive component,
    /// the island preloads, and the loader.
    pub fn head_assets(ctx: *const Context, writer: *std.Io.Writer) !void {
        std.debug.assert(ctx.app.css.len > 0);
        std.debug.assert(ctx.app.version.len == 16);

        if (ctx.deps) |deps| {
            deps.record_asset();
        }

        try ctx.write_fonts(writer);
        try @import("alternates.zig").write_links(ctx, writer);
        try @import("site_output.zig").write_head(ctx, writer);
        try writer.writeAll("<style>");
        try writer.writeAll(ctx.app.css);
        try writer.writeAll("</style>");

        if (ctx.preview) {
            try writer.writeAll(preview_report);
        } else {
            try ctx.write_module(writer, "toolbar.js");
        }

        const page = ctx.page orelse return;

        if (page.has_interactive) {
            try @import("language.zig").write_script(ctx, writer, ctx.app.base());

            for (ctx.app.stores_imports) |path| {
                try ctx.write_module(writer, path);
            }

            try ctx.write_module(writer, "stores.js");

            for (ctx.app.spec.interactive_modules) |path| {
                try ctx.write_module(writer, path);
            }
        }

        if (!page.page_islands()) {
            return;
        }

        const base = if (ctx.place.address.len == 0)
            ctx.app.base()
        else
            try std.mem.concat(ctx.arena, u8, &.{ ctx.app.base(), ctx.place.address });

        try write_preloads(writer, base, page);

        if (ctx.app.options.dev) {
            try writer.writeAll(island_tint);
        }

        try writer.print(island_conditions, .{ctx.project.hint_cookie});
        try ctx.write_module(writer, "islands.js");
    }

    /// What plugins add to the end of every page, written where the app closes the body.
    pub fn body_end(ctx: *const Context, writer: *std.Io.Writer) !void {
        std.debug.assert(ctx.app.spec.name.len > 0);
        std.debug.assert(ctx.app.version.len == 16);

        try @import("site_output.zig").write_end(ctx, writer);
    }

    /// Each of the app's fonts as the stylesheet that serves it, before the app's own.
    fn write_fonts(ctx: *const Context, writer: *std.Io.Writer) !void {
        std.debug.assert(ctx.app.spec.fonts.len <= model_app.fonts_max);
        std.debug.assert(ctx.app.spec.name.len > 0);

        for (ctx.app.spec.fonts) |font| {
            if (font.url.len > 0) {
                try writer.writeAll("<link rel=\"stylesheet\" href=\"");
                try engine.render.escape(writer, font.url);
                try writer.writeAll("\">");
            }

            for (font.faces) |face| {
                // A file of the media library starts where the site's media is served.
                const library_file = std.mem.startsWith(u8, face.src, media_base_module.prefix);
                const start = if (library_file) try ctx.media_base() else "";

                try write_face(writer, font.family, start, face);
            }
        }
    }

    /// One hosted file as an `@font-face`, its source after `start`; the family and the
    /// source were checked when the font was written (`design.valid_font_face`), and `start`
    /// by `media_base.valid`, so none can end the rule.
    fn write_face(
        writer: *std.Io.Writer,
        family: []const u8,
        start: []const u8,
        face: model_app.FontFace,
    ) !void {
        std.debug.assert(family.len > 0 and face.src.len > 0);
        std.debug.assert(face.weight_min <= face.weight_max);

        const style: []const u8 = if (face.italic) "italic" else "normal";

        try writer.print("<style>@font-face{{font-family:\"{s}\";font-weight:{d} {d};" ++
            "font-style:{s};font-display:swap;src:url(\"{s}{s}\")}}</style>", .{
            family,
            face.weight_min,
            face.weight_max,
            style,
            start,
            face.src,
        });
    }

    /// One module its own low-priority script: nothing on screen waits for it.
    fn write_module(ctx: *const Context, writer: *std.Io.Writer, path: []const u8) !void {
        std.debug.assert(path.len > 0);
        std.debug.assert(std.mem.endsWith(u8, path, ".js"));

        // `data-publr-base`: the path the project is served under, for the toolbar's calls;
        // `data-publr-hint`: the project's signed-in hint cookie.
        try writer.print("<script type=\"module\" async fetchpriority=\"low\" " ++
            "src=\"{s}{s}{s}?v={s}\" data-publr-base=\"{s}\" data-publr-hint=\"{s}\">" ++
            "</script>", .{
            ctx.app.base(),
            assets_prefix,
            path,
            &ctx.app.version,
            model_app.path_of(ctx.app.options.base_url),
            ctx.project.hint_cookie,
        });
    }

    /// A class attribute's value by the names the app's sheet styles it by, escaped.
    pub fn write_classes(ctx: *const Context, writer: *std.Io.Writer, classes: []const u8) !void {
        std.debug.assert(ctx.app.book_arena != null);
        std.debug.assert(ctx.app.book.marker_names.len == ctx.app.book.classes.len);

        jit.book.write(&ctx.app.book, writer, &.{classes}) catch |err| switch (err) {
            error.TooManyClasses => try template_render.escape(writer, classes),
            else => |other| return other,
        };
    }

    /// The app's class book, for its interactive components (`publr_jit.Book`).
    pub fn class_book(ctx: *const Context) ?*const anyopaque {
        std.debug.assert(ctx.app.book_arena != null);

        return &ctx.app.book;
    }

    /// The path the project is served under (`/environments/dev`), before a root path a
    /// template wrote in a URL attribute; empty at the root.
    pub fn url_base(ctx: *const Context) []const u8 {
        std.debug.assert(ctx.app.options.base_url.len > 0);

        const base = ctx.preview_base orelse ctx.app.link_root();

        if (ctx.place.address.len == 0) {
            return base;
        }

        return std.mem.concat(ctx.arena, u8, &.{ base, ctx.place.address }) catch base;
    }

    /// Where the media library's addresses start on this page: what a plugin gave, else the
    /// path the project is served under. Never the language's (`/en`): a file has one address,
    /// whatever language the page showing it is in.
    pub fn media_base(ctx: *const Context) ![]const u8 {
        std.debug.assert(ctx.app.options.base_url.len > 0);

        const origin = try ctx.media_origin();

        return if (origin.len > 0) origin else ctx.preview_base orelse ctx.app.link_root();
    }

    /// Where a plugin has media addresses start, through the mod `media.base`
    /// (`sdk/media_base.zig`); empty for the site's own. Read once a render; a page depends
    /// on it as it depends on what it reads.
    pub fn media_origin(ctx: *const Context) ![]const u8 {
        std.debug.assert(ctx.app.spec.name.len > 0);

        if (ctx.memo) |memo| {
            if (memo.media_origin) |read| {
                return read;
            }
        }

        if (ctx.deps) |deps| {
            deps.record_key(media_base_module.dependency_key);
        }

        var sdk_ctx = ctx.sdk_context();
        const base = try media_base_module.of(&sdk_ctx);

        std.debug.assert(base.len == 0 or base[0] != '/');

        if (ctx.memo) |memo| {
            memo.media_origin = base;
        }

        return base;
    }

    /// An `/_app/...` URL under the app's mount, with the fingerprint of the build. The
    /// compiler refused any other, so only a query or fragment makes one unknown here.
    pub fn asset_url(ctx: *const Context, writer: *std.Io.Writer, path: []const u8) !void {
        std.debug.assert(std.mem.startsWith(u8, path, assets_prefix));
        std.debug.assert(ctx.app.version.len == 16);

        const relative = path[assets_prefix.len..];

        try writer.writeAll(ctx.app.base());

        if (!std.mem.eql(u8, relative, stylesheet) and ctx.app.asset(relative) == null) {
            return writer.writeAll(path);
        }

        if (ctx.deps) |deps| {
            deps.record_asset();
        }

        try writer.print("{s}?v={s}", .{ path, &ctx.app.version });
    }

    pub fn param(ctx: *const Context, name: []const u8) ?[]const u8 {
        std.debug.assert(name.len > 0);
        std.debug.assert(ctx.app.pages().routes.len > 0);

        return if (std.mem.eql(u8, name, "slug")) ctx.params.slug else null;
    }

    /// A build's `getEntry` found no published record: the build stops, naming the template
    /// and the type (and the slug), and saying to publish it.
    pub fn report_missing_entry(
        ctx: *const Context,
        template: []const u8,
        type_id: []const u8,
        slug: ?[]const u8,
    ) void {
        std.debug.assert(template.len > 0);
        std.debug.assert(type_id.len > 0);

        if (ctx.request != null) {
            return;
        }

        const reason = ctx.app.options.diagnostic orelse return;

        if (slug) |named| {
            reason.set("[{s}] `{s}`: no published entry of type '{s}' with slug '{s}'; " ++
                "publish the required content before building", .{
                ctx.app.spec.name,
                template,
                type_id,
                named,
            });
        } else {
            reason.set("[{s}] `{s}`: no published entry of type '{s}'; " ++
                "publish the required content before building", .{
                ctx.app.spec.name,
                template,
                type_id,
            });
        }
    }

    pub fn report_javascript_error(ctx: *const Context, message: []const u8) void {
        std.debug.assert(message.len > 0);
        const reason = ctx.app.options.diagnostic orelse return;

        // What the host said first (a record not published) is the reason; the engine's
        // message about it is only its echo.
        if (reason.len > 0) {
            return;
        }

        reason.set("[{s}] template JavaScript: {s}", .{ ctx.app.spec.name, message });
    }

    /// `Publr.build.getEntry()`: the live record of `type_id` whose slug is `slug`. A type
    /// the site has no (public) record of has no entries: not found.
    pub fn entry(ctx: *const Context, type_id: []const u8, slug: []const u8) !Entry {
        std.debug.assert(type_id.len > 0);
        std.debug.assert(ctx.app.pages().routes.len > 0);

        try ctx.refuse_settings(type_id);

        if (ctx.shown) |given| {
            const own_slug = std.mem.eql(u8, slug, ctx.params.slug orelse "");

            if (own_slug and std.mem.eql(u8, given.type, type_id)) {
                return given;
            }
        }

        if (slug.len == 0) {
            return error.EntryNotFound;
        }

        // Found, the page depends on that record alone: its slug changing, or its leaving,
        // raises its own key, and no other record of the type can hold the slug meanwhile.
        // Never on the type: that is a listing's. Not found, the render fails and nothing is
        // kept; closed to this reader, the access check behind `closed_entry` records that the
        // page depends on who reads it, so it is drawn per visitor and never built.
        var sdk_ctx = ctx.sdk_context();

        sdk_ctx.reads = null;

        const listed = registry.SDK.dispatch(&sdk_ctx, record_operations.List, .{
            .type = type_id,
            .slug = slug,
            .limit = 1,
        }) catch |err| switch (err) {
            error.NotFound => return ctx.term_entry(type_id, slug),
            else => return err,
        };

        if (listed.records.len == 0) {
            return ctx.closed_entry(type_id, slug);
        }

        try ctx.refuse_left_out(type_id, slug, listed.records[0].id);

        return ctx.load(listed.records[0].id);
    }

    /// Not found when `id` is the page's own record and its route's `where` leaves it out: the
    /// address then answers as one no record has. A preview shows it all the same.
    fn refuse_left_out(
        ctx: *const Context,
        type_id: []const u8,
        slug: []const u8,
        id: []const u8,
    ) !void {
        std.debug.assert(type_id.len > 0);
        std.debug.assert(id.len > 0);

        const route = ctx.route orelse return;
        const template = &ctx.app.pages().templates[route.template];
        const read = template.entry orelse return;
        const own = route.kind == .dynamic and std.mem.eql(u8, read.type_id, type_id) and
            std.mem.eql(u8, slug, ctx.params.slug orelse "");
        const known = if (ctx.memo) |memo| memo.route_shows else false;

        if (!own or known or ctx.preview or ctx.shown != null) {
            return;
        }

        const code = ctx.place.code;

        if (!try route_records.shows(ctx.project, ctx.arena, template, code, id)) {
            return error.EntryNotFound;
        }

        if (ctx.memo) |memo| {
            memo.route_shows = true;
        }
    }

    /// The live record of `type_id` at `slug` that access keeps from this reader: what
    /// stands in its place (its type, why, the message), so the page says "Sign in" rather
    /// than not found. Not found when there is no such live record at all.
    fn closed_entry(ctx: *const Context, type_id: []const u8, slug: []const u8) !Entry {
        std.debug.assert(type_id.len > 0);
        std.debug.assert(slug.len > 0);

        var system = ctx.sdk_context();

        system.caller = .system;
        system.reads = null;

        const listed = registry.SDK.dispatch(&system, record_operations.List, .{
            .type = type_id,
            .slug = slug,
            .limit = 1,
        }) catch return error.EntryNotFound;

        if (listed.records.len == 0) {
            return error.EntryNotFound;
        }

        try ctx.refuse_left_out(type_id, slug, listed.records[0].id);

        const closed = try ctx.restriction(listed.records[0].id) orelse {
            return error.EntryNotFound;
        };
        const by_access = std.mem.eql(u8, closed.reason, "sign_in") or
            std.mem.eql(u8, closed.reason, "access");

        // The access check says the page depends on who reads it; it also depends on this
        // record, so a change to who may read it draws the page again.
        if (by_access) {
            if (ctx.deps) |deps| {
                deps.record_entry(listed.records[0].id);
            }
        }

        return if (by_access) closed else error.EntryNotFound;
    }

    /// `getEntry` naming a taxonomy: its live term whose slug is `slug`.
    fn term_entry(ctx: *const Context, handle: []const u8, slug: []const u8) !Entry {
        std.debug.assert(handle.len > 0);
        std.debug.assert(slug.len > 0);

        var sdk_ctx = ctx.sdk_context();
        const listed = registry.SDK.dispatch(&sdk_ctx, term_operations.List, .{
            .taxonomy = handle,
            .slug = slug,
            .limit = 1,
            .documents = true,
        }) catch |err| switch (err) {
            error.NotFound => return error.EntryNotFound,
            else => return err,
        };

        if (listed.terms.len == 0) {
            return error.EntryNotFound;
        }

        try ctx.refuse_left_out(handle, slug, listed.terms[0].id);

        return ctx.adopt_term(listed.terms[0], listed.documents[0]);
    }

    /// `Publr.build.getEntry({ type })` outside a `[slug]` template: the type's newest live
    /// record, for a type that holds one (the site's settings).
    pub fn first(ctx: *const Context, type_id: []const u8) !Entry {
        std.debug.assert(type_id.len > 0);
        std.debug.assert(ctx.app.pages().routes.len > 0);

        try ctx.refuse_settings(type_id);

        const found = try ctx.live_records(type_id, .{
            .limit = 1,
        });

        if (found.len == 0) {
            return error.EntryNotFound;
        }

        return found[0];
    }

    /// `Publr.build.getCollection({ type, limit, offset })`: the type's live records,
    /// newest first; given a taxonomy's handle, its live terms (`terms`). A type the site
    /// does not have yet (a fresh install, a type not public) is an empty collection: the
    /// read is recorded, so the type's arrival rebuilds the page.
    pub fn query(ctx: *const Context, type_id: []const u8, options: QueryOptions) ![]const Entry {
        std.debug.assert(type_id.len > 0);
        std.debug.assert(query_limit_default <= query_limit_max);

        try ctx.refuse_settings(type_id);

        return ctx.live_records(type_id, options);
    }

    /// `Publr.build.settings(name)`: the set's saved values; null when it has none yet, or
    /// there is no such set. The page depends on the set either way, so a first save, or the
    /// set's arrival, builds it again.
    pub fn settings(ctx: *const Context, name: []const u8) !?Entry {
        std.debug.assert(name.len > 0);

        if (try ctx.type_kind(name)) |kind| {
            if (kind != .settings) {
                return error.ContentIsReadWithGetEntryOrGetCollection;
            }
        }

        const found = try ctx.live_records(name, .{
            .limit = 1,
        });

        return if (found.len == 0) null else found[0];
    }

    /// A content read naming a settings set fails, saying what reads it.
    pub fn refuse_settings(ctx: *const Context, type_id: []const u8) !void {
        std.debug.assert(type_id.len > 0);

        if (try ctx.type_kind(type_id) == .settings) {
            return error.SettingsAreReadWithPublrBuildSettings;
        }
    }

    /// The kind of the type `type_id`; null when the site has no such type.
    fn type_kind(ctx: *const Context, type_id: []const u8) !?Kind {
        std.debug.assert(type_id.len > 0);

        var sdk_ctx = ctx.sdk_context();
        const row = try @import("../../operations/content_type.zig").find_raw(&sdk_ctx, type_id);

        return if (row) |found| found.def.kind else null;
    }

    fn live_records(
        ctx: *const Context,
        type_id: []const u8,
        options: QueryOptions,
    ) ![]const Entry {
        std.debug.assert(type_id.len > 0);

        if (ctx.deps) |deps| {
            deps.record_type(type_id);
        }

        var sdk_ctx = ctx.sdk_context();
        const listed = registry.SDK.dispatch(&sdk_ctx, record_operations.List, .{
            .type = type_id,
            .order = .created_desc,
            .limit = @min(options.limit orelse query_limit_default, query_limit_max),
            .offset = options.offset orelse 0,
            .documents = true,
        }) catch |err| switch (err) {
            error.NotFound => return ctx.terms(type_id, options),
            else => return err,
        };
        const entries = try ctx.arena.alloc(Entry, listed.records.len);

        for (listed.records, listed.documents, entries) |record, text, *out| {
            out.* = try ctx.adopt(record, text);
        }

        return entries;
    }

    /// A taxonomy's live terms as a collection, newest first, each an entry of the
    /// taxonomy's type; `term.list` writes the read down (the taxonomy and every term), so a
    /// term's change rebuilds the page. No such taxonomy (or not public): empty.
    fn terms(ctx: *const Context, handle: []const u8, options: QueryOptions) ![]const Entry {
        std.debug.assert(handle.len > 0);
        std.debug.assert(query_limit_default <= query_limit_max);

        var sdk_ctx = ctx.sdk_context();
        const listed = registry.SDK.dispatch(&sdk_ctx, term_operations.List, .{
            .taxonomy = handle,
            .order = .created_desc,
            .limit = @min(options.limit orelse query_limit_default, query_limit_max),
            .offset = options.offset orelse 0,
            .documents = true,
        }) catch |err| switch (err) {
            error.NotFound => return &.{},
            else => return err,
        };
        const entries = try ctx.arena.alloc(Entry, listed.terms.len);

        for (listed.terms, listed.documents, entries) |term, text, *out| {
            out.* = try ctx.adopt_term(term, text);
        }

        return entries;
    }

    /// `Publr.build.getReferences(entry, 'field')`: the records `ids` name, in that order.
    /// One the reader may not read here stands as a restricted entry (its type and why);
    /// one not published yet is left out. Every id is written down anyway, so the
    /// target's arrival rebuilds the page.
    pub fn references(ctx: *const Context, ids: []const []const u8) ![]const Entry {
        std.debug.assert(ids.len <= references_max);
        std.debug.assert(ctx.app.pages().routes.len > 0);

        var entries: std.ArrayList(Entry) = .empty;

        for (ids) |id| {
            if (id.len == 0) continue;
            if (ctx.deps) |deps| {
                deps.record_entry(id);
            }

            const found = ctx.load(id) catch |err| switch (err) {
                error.EntryNotFound => {
                    const restricted = try ctx.restriction(id) orelse continue;

                    try entries.append(ctx.arena, restricted);
                    continue;
                },
                else => return err,
            };

            try entries.append(ctx.arena, found);
        }

        return entries.items;
    }

    /// `Publr.build.getReference(entry, 'field')`: the first record `ids` name the reader
    /// reads or may not (restricted, as in `references`), else a blank entry (empty `_id` and
    /// `_type`, no fields), so a template reads `settings.theme ?? "cream"` whether or not the
    /// field points anywhere.
    pub fn reference(ctx: *const Context, ids: []const []const u8) !Entry {
        std.debug.assert(ids.len <= references_max);
        std.debug.assert(ctx.app.pages().routes.len > 0);

        const found = try ctx.references(ids);

        if (found.len > 0) {
            return found[0];
        }

        const empty: std.json.Value = .{
            .object = .empty,
        };

        return .{
            .id = "",
            .type = "",
            .slug = null,
            .title = "",
            .created_at = "",
            .updated_at = "",
            .data = .{
                .arena = ctx.arena,
                .document = empty,
            },
        };
    }

    /// What stands for a record the reader may not read here: its type and why, nothing
    /// else of it; null when nothing stands in the way (not published yet).
    fn restriction(ctx: *const Context, id: []const u8) !?Entry {
        std.debug.assert(id.len > 0);
        std.debug.assert(ctx.project.connection.transaction_depth == 0);

        var sdk_ctx = ctx.sdk_context();
        const reach = registry.SDK.dispatch(&sdk_ctx, record_operations.Reach, .{
            .id = id,
        }) catch |err| switch (err) {
            error.Invalid => return null,
            else => return err,
        };
        const reason = reach.reason orelse return null;
        const empty: std.json.Value = .{
            .object = .empty,
        };

        return .{
            .id = "",
            .type = reach.type,
            .slug = null,
            .title = "",
            .created_at = "",
            .updated_at = "",
            .data = .{
                .arena = ctx.arena,
                .document = empty,
            },
            .restricted = true,
            .reason = @tagName(reason),
            .message = reach.message,
        };
    }

    /// The record's document, and the read written down; the memo answers a repeat.
    pub fn load(ctx: *const Context, id: []const u8) !Entry {
        std.debug.assert(id.len > 0);
        std.debug.assert(ctx.project.connection.transaction_depth == 0);

        if (ctx.deps) |deps| {
            deps.record_entry(id);
        }

        if (ctx.memo) |memo| {
            if (memo.entries.get(id)) |known| {
                return known;
            }
        }

        const loaded = try ctx.fetch(id);

        if (ctx.memo) |memo| {
            try memo.entries.put(ctx.arena, loaded.id, loaded);
        }

        return loaded;
    }

    fn fetch(ctx: *const Context, id: []const u8) !Entry {
        std.debug.assert(id.len > 0);
        std.debug.assert(ctx.project.auth.secret.len > 0);

        var sdk_ctx = ctx.sdk_context();
        const got = registry.SDK.dispatch(&sdk_ctx, record_operations.Get, .{
            .id = id,
        }) catch |err| switch (err) {
            error.NotFound => return ctx.fetch_term(id),
            else => return err,
        };
        return ctx.entry_of(got.record, got.document);
    }

    /// A term a reference names (a record filed under it), through `term.get`, which writes
    /// the read down; not a term the reader reads here: not found.
    fn fetch_term(ctx: *const Context, id: []const u8) !Entry {
        std.debug.assert(id.len > 0);
        std.debug.assert(ctx.project.connection.transaction_depth == 0);

        var sdk_ctx = ctx.sdk_context();
        const got = registry.SDK.dispatch(&sdk_ctx, term_operations.Get, .{
            .id = id,
        }) catch |err| switch (err) {
            error.NotFound, error.Invalid => return error.EntryNotFound,
            else => return err,
        };

        var placed = try ctx.entry_of(got.term, got.document);

        placed.parent = try ctx.parent_shown(got.parent);
        return placed;
    }

    /// A record and its document as templates read them: its tree read over its bytes.
    fn entry_of(ctx: *const Context, record: record_operations.Record, text: Json) !Entry {
        std.debug.assert(record.id.len > 0);

        const document = text.tree(ctx.arena) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.EntryNotFound;
        };

        if (document != .object) {
            return error.EntryNotFound;
        }

        return .{
            .id = record.id,
            .type = record.type,
            .slug = record.slug,
            .title = record.title,
            .created_at = try query_time(ctx.arena, record.created_at),
            .updated_at = try query_time(ctx.arena, record.updated_at),
            .data = .{
                .arena = ctx.arena,
                .document = document,
                .owner = ctx,
                .type = record.type,
            },
        };
    }

    /// A field's value as its plugin kind's `.text` reads it; null for a core kind's field.
    fn kind_text(
        ctx: *const Context,
        handle: []const u8,
        key: []const u8,
        value: std.json.Value,
    ) ?[]const u8 {
        std.debug.assert(key.len > 0);

        if (handle.len == 0) {
            return null;
        }

        var sdk_ctx = ctx.sdk_context();
        const fields = ctx.fields_of(&sdk_ctx, handle) orelse return null;

        for (fields) |field| {
            if (std.mem.eql(u8, field.name, key)) {
                const text = model_kinds.lookup(registry.kinds(&sdk_ctx), field.kind).text;

                return (text orelse return null)(&sdk_ctx, field.kind, value);
            }
        }

        return null;
    }

    fn fields_of(
        ctx: *const Context,
        sdk_ctx: *sdk.Ctx,
        handle: []const u8,
    ) ?[]const model_field.Def {
        std.debug.assert(handle.len > 0);

        if (ctx.memo) |memo| {
            if (memo.fields.get(handle)) |known| {
                return known;
            }
        }

        const row = content_type.find_raw(sdk_ctx, handle) catch return null;
        const fields = (row orelse return null).def.fields;

        if (ctx.memo) |memo| {
            // Unremembered, it is read again next time.
            memo.fields.put(ctx.arena, handle, fields) catch return fields;
        }

        return fields;
    }

    /// A listed record, its document read with its page: remembered like a loaded one.
    pub fn adopt(ctx: *const Context, record: record_operations.Record, text: Json) !Entry {
        std.debug.assert(record.id.len > 0);

        if (ctx.deps) |deps| {
            deps.record_entry(record.id);
        }

        if (ctx.memo) |memo| {
            if (memo.entries.get(record.id)) |known| {
                return known;
            }
        }

        const adopted = try ctx.entry_of(record, text);

        if (ctx.memo) |memo| {
            try memo.entries.put(ctx.arena, adopted.id, adopted);
        }

        return adopted;
    }

    /// A term a list answered, adopted as `adopt` does, with its `parent`.
    fn adopt_term(ctx: *const Context, term: record_operations.Record, text: Json) !Entry {
        std.debug.assert(term.id.len > 0);

        if (ctx.deps) |deps| {
            deps.record_entry(term.id);
        }

        if (ctx.memo) |memo| {
            if (memo.entries.get(term.id)) |known| {
                return known;
            }
        }

        var sdk_ctx = ctx.sdk_context();
        const got = registry.SDK.dispatch(&sdk_ctx, term_operations.Get, .{
            .id = term.id,
        });
        const above = if (got) |read| read.parent else |err| switch (err) {
            error.NotFound, error.Invalid => null,
            else => return err,
        };
        var adopted = try ctx.entry_of(term, text);

        adopted.parent = try ctx.parent_shown(above);

        if (ctx.memo) |memo| {
            try memo.entries.put(ctx.arena, adopted.id, adopted);
        }

        return adopted;
    }

    /// The term above, when this reader reads it too (`term.get` writes the read down, so
    /// its change rebuilds the page); else null, as GROQ's `parent` reads it.
    fn parent_shown(ctx: *const Context, above: ?[]const u8) !?[]const u8 {
        const id = above orelse return null;

        std.debug.assert(id.len > 0);

        if (ctx.deps) |deps| {
            deps.record_entry(id);
        }

        if (ctx.memo) |memo| {
            if (memo.entries.contains(id)) {
                return id;
            }
        }

        var sdk_ctx = ctx.sdk_context();
        _ = registry.SDK.dispatch(&sdk_ctx, term_operations.Get, .{
            .id = id,
        }) catch |err| switch (err) {
            error.NotFound, error.Invalid => return null,
            else => return err,
        };

        return id;
    }

    pub const get_record = @import("reads.zig").get_record;
    pub const find_records = @import("reads.zig").find_records;
    pub const call_with = @import("reads.zig").call_with;
    pub const run_query = @import("reads.zig").run_query;
    pub const media = @import("reads.zig").media;
    pub const money_code = @import("money.zig").code;
    pub const money = @import("money.zig").write;
    pub const zone_rule = @import("zone.zig").rule;
    /// The page's language: `Publr.t`'s catalogue for its templates and components.
    pub const language = @import("language.zig").of;

    /// `Publr.build.locale()`: the language the page is in (`pl`, the main one's `en`);
    /// empty on a site without languages.
    pub fn locale(ctx: *const Context) []const u8 {
        std.debug.assert(ctx.place.locale.len <= model_dimension.code_len_max);
        std.debug.assert(ctx.place.address.len == 0 or ctx.place.locale.len > 0);

        return ctx.place.locale;
    }

    /// `Publr.build.languages()`: the page in every language, `{ code, label, href,
    /// current, main }` each, the main one first; `[]` on a site without languages. A tree
    /// the template engine builds its value from, no JSON between.
    pub fn languages(ctx: *const Context) !std.json.Value {
        std.debug.assert(ctx.app.url.len > 0);

        const all = try @import("alternates.zig").of(ctx);

        return @import("../../publr/json_tree_writer.zig").of(ctx.arena, all);
    }

    /// `Publr.build.managed()`: whether someone else runs this site and keeps its Publr up to
    /// date (Publr Cloud, `PUBLR_UPDATES=managed`); false where it runs on its own.
    pub fn managed(ctx: *const Context) bool {
        std.debug.assert(ctx.app.built_at >= 0);
        std.debug.assert(ctx.app.css.len > 0);

        const updater = ctx.project.updater orelse return false;

        return updater.managed;
    }

    /// `Publr.build.base()`: where the app's own links start, from its mount as it stands
    /// (`/pos`; empty at the root or on its own host). A changed mount rebuilds the app, so a
    /// page never holds an old one.
    pub fn app_base(ctx: *const Context) []const u8 {
        std.debug.assert(ctx.app.spec.name.len > 0);

        return ctx.app.mount_path();
    }

    /// `Publr.build.baseUrl()`: the app's full address as it stands, a build input like the
    /// mount: a new address rebuilds the app.
    pub fn app_url(ctx: *const Context) []const u8 {
        std.debug.assert(ctx.app.url.len > 0);
        std.debug.assert(std.mem.indexOf(u8, ctx.app.url, "://") != null);

        return ctx.app.url;
    }

    /// `Date`'s now in a template built ahead: when the app was last built, in milliseconds.
    pub fn build_time(ctx: *const Context) i64 {
        std.debug.assert(ctx.app.built_at >= 0);
        std.debug.assert(ctx.app.css.len > 0);

        return ctx.app.built_at;
    }

    /// `Date`'s now in a dynamic template: the request's clock; the build's in a prerender pass.
    pub fn now(ctx: *const Context) i64 {
        std.debug.assert(ctx.app.built_at >= 0);
        std.debug.assert(ctx.app.css.len > 0);

        if (ctx.request == null) {
            return ctx.app.built_at;
        }

        return ctx.project.now_ms();
    }

    /// The caller a per-request render reads records as: the request's session user, within
    /// that user's grant and live records only (see `sdk_context`).
    pub fn caller_of(
        project: *const Project,
        app: *const App,
        arena: std.mem.Allocator,
        request: *const http.Request,
    ) identity_module.IdentifyError!sdk.Caller {
        std.debug.assert(project.connection.transaction_depth == 0);
        std.debug.assert(app.spec.name.len > 0);

        return (try identify(project, app, arena, request)).caller;
    }

    /// `Publr.request.session`: the request's cookie resolved to a user. Nobody, without a
    /// request.
    pub fn session(ctx: *const Context) !Session {
        std.debug.assert(ctx.project.connection.transaction_depth == 0);
        std.debug.assert(!ctx.live or ctx.request != null);

        const request = ctx.request orelse return .{};
        const identity = try identify(ctx.project, ctx.app, ctx.arena, request);

        return .{
            .email = if (identity.email.len > 0) identity.email else null,
        };
    }

    /// `Publr.request.visitor`: the id Publr keeps for this visitor; empty without a request
    /// (a build, a prerender).
    pub fn visitor(ctx: *const Context) []const u8 {
        std.debug.assert(ctx.visitor_id.len <= 64);
        std.debug.assert(ctx.request != null or ctx.visitor_id.len == 0);

        return ctx.visitor_id;
    }

    /// `Publr.request.query('error')`: a value from the address's query string, decoded;
    /// null when it is not there.
    pub fn query_param(ctx: *const Context, name: []const u8) !?[]const u8 {
        std.debug.assert(name.len > 0);

        const request = ctx.request orelse return null;
        const query_text = request.query();

        if (query_text.len == 0) {
            return null;
        }

        const form = http.Form.parse(ctx.arena, query_text) orelse return null;

        return form.text(name);
    }

    /// `Publr.request.header('name')`.
    pub fn header(ctx: *const Context, name: []const u8) ?[]const u8 {
        std.debug.assert(name.len > 0);
        std.debug.assert(!ctx.live or ctx.request != null);

        const request = ctx.request orelse return null;

        return request.header(name);
    }

    /// `Publr.request.cookie('name')`: one cookie's value, raw.
    pub fn cookie(ctx: *const Context, name: []const u8) ?[]const u8 {
        std.debug.assert(name.len > 0);
        std.debug.assert(!ctx.live or ctx.request != null);

        const request = ctx.request orelse return null;
        const header_text = request.header("cookie") orelse return null;

        return identity_module.cookie_value(header_text, name);
    }

    /// `Publr.request.call('<namespace>.<verb>')`: runs the operation as the visitor, through
    /// the same pipeline as the API. Only a read runs from a page (a write fails the render);
    /// a prefetch runs nothing. A refused or failed call is a blank entry, so the page stays
    /// up; a finished one carries the operation's output as its `data`.
    pub fn call(ctx: *const Context, operation: []const u8) !Entry {
        std.debug.assert(operation.len > 0);
        std.debug.assert(ctx.project.connection.transaction_depth == 0);

        const blank = try ctx.reference(&.{});
        const request = ctx.request orelse return blank;

        if (prefetch(request)) {
            return blank;
        }

        // Unrolled once over every operation: the budget grows with the list.
        @setEvalBranchQuota(1000 + registry.SDK.operations.len * 8);

        inline for (registry.SDK.operations) |Operation| {
            if (std.mem.eql(u8, Operation.name, operation)) {
                return ctx.run(Operation, blank);
            }
        }

        return error.UnknownOperation;
    }

    fn run(ctx: *const Context, comptime Operation: type, blank: Entry) !Entry {
        std.debug.assert(Operation.name.len > 0);
        std.debug.assert(blank.id.len == 0);

        if (Operation.kind != .read) {
            return error.FrontmatterCallRefused;
        }

        const tree_writer = @import("../../publr/json_tree_writer.zig");
        // A call from a page sends nothing: it runs only an operation whose every input has
        // a default.
        const in: Operation.In = if (comptime all_defaulted(Operation.In))
            .{}
        else
            return error.FrontmatterCallNeedsInput;
        var sdk_ctx = if (ctx.request) |request|
            identity_module.request_context(ctx.project, request, ctx.arena, ctx.caller)
        else
            identity_module.context(ctx.project, ctx.arena, ctx.caller);

        sdk_ctx.app = ctx.app.spec.name;
        // What its templates call by name is routed by the day the app was written against.
        sdk_ctx.api = ctx.app.spec.api;
        sdk_ctx.app_plugins = ctx.app.spec.plugins;
        sdk_ctx.app_reach = ctx.app.spec.name;
        sdk_ctx.visitor = ctx.visitor_id;

        sdk_ctx.reads = ctx.reads();

        sdk_ctx.held_keys = if (ctx.memo) |memo| &memo.held else null;

        var result = blank;
        // A refusal reads as `failed`, its words as `error`.
        const out = registry.SDK.dispatch(&sdk_ctx, Operation, in) catch |err| {
            result.state = "failed";
            result.failure = if (sdk_ctx.failure) |failure| failure.message else @errorName(err);

            return result;
        };
        // The answer as the tree its JSON would read back to, with no JSON written.
        // Dropped error: an answer with no JSON shape (a number not finite) reads blank, as
        // one whose JSON did not read back did.
        const document = tree_writer.of(ctx.arena, out) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.WriteFailed => return blank,
        };

        if (document != .object) {
            return blank;
        }

        result.data = .{
            .arena = ctx.arena,
            .document = document,
        };
        result.state = "answered";

        return result;
    }

    fn all_defaulted(comptime In: type) bool {
        comptime {
            std.debug.assert(@typeInfo(In) == .@"struct");

            for (@typeInfo(In).@"struct".field_attrs) |attrs| {
                if (attrs.default_value_ptr == null) {
                    return false;
                }
            }

            return true;
        }
    }

    /// `Publr.request.userField('<group>.<field>')`: the signed-in user's custom field as
    /// text, read as the system for the caller's own account; null when nobody is signed
    /// in, or the field is empty.
    pub fn user_field(ctx: *const Context, path: []const u8) !?[]const u8 {
        std.debug.assert(path.len > 0);
        std.debug.assert(!ctx.live or ctx.request != null);

        const request = ctx.request orelse return null;
        const identity = try identify(ctx.project, ctx.app, ctx.arena, request);
        const user_id = identity.caller.user_id() orelse return null;

        return user_field_of(ctx.project, ctx.arena, user_id, path);
    }

    /// `Publr.request.redirect(path)`: the page answers `303 See Other` to `path`, which
    /// must be a path on this site (`/spaces/ada`), never another host or a scheme.
    pub fn redirect(ctx: *const Context, path: []const u8) !void {
        std.debug.assert(path.len > 0);
        std.debug.assert(!ctx.live or ctx.request != null);

        const slot = ctx.redirect_to orelse return error.RedirectUnavailable;

        if (!local_path(path)) {
            return error.RedirectNotLocal;
        }

        slot.* = path;
    }

    /// Every template a render goes through is a dependency of the artifact, and every
    /// script module (`.js`, `.ts`) a template imports.
    pub fn record_template(ctx: *const Context, rel: []const u8) void {
        std.debug.assert(rel.len > 0);
        std.debug.assert(std.mem.endsWith(u8, rel, ".publr") or
            std.mem.endsWith(u8, rel, ".md") or std.mem.endsWith(u8, rel, ".js") or
            std.mem.endsWith(u8, rel, ".ts"));

        if (ctx.deps) |deps| {
            deps.record_template(rel);
        }
    }

    pub fn sdk_context(ctx: *const Context) sdk.Ctx {
        std.debug.assert(ctx.project.connection.transaction_depth == 0);
        std.debug.assert(ctx.live or ctx.preview or ctx.caller == .anonymous);
        std.debug.assert(ctx.deps == null or ctx.caller == .anonymous or ctx.watched != null);

        var sdk_ctx = identity_module.context(ctx.project, ctx.arena, ctx.caller);
        // A preview reads as whoever opened it, every record as its edit copy; a page drawn
        // for a visitor reads live records only.
        sdk_ctx.delivery = !ctx.preview;
        sdk_ctx.preview = ctx.preview;
        sdk_ctx.view_as = ctx.view_as;
        sdk_ctx.held_keys = if (ctx.memo) |memo| &memo.held else null;
        sdk_ctx.visitor = ctx.visitor_id;
        sdk_ctx.referer = if (ctx.request) |request| identity_module.referer_of(request) else "";

        // What a dynamic access rule and a plugin's reader keys are told about the request.
        if (ctx.request) |request| {
            if (ctx.live) {
                sdk_ctx.cookies = request.header("cookie") orelse "";
                sdk_ctx.address = sdk.limits.address_of(
                    ctx.arena,
                    request.peer(),
                    request.header("x-forwarded-for"),
                );
            }
        }

        sdk_ctx.app = ctx.app.spec.name;
        sdk_ctx.api = ctx.app.spec.api;
        sdk_ctx.app_plugins = ctx.app.spec.plugins;
        sdk_ctx.app_reach = ctx.app.spec.name;
        sdk_ctx.address_code = ctx.place.code;
        // The page's own reads, drawn on the server, are the site's code and not the
        // visitor's calls: the page view itself is counted once, where it is served.
        sdk_ctx.limits = null;

        // A plugin's words on the page are in the page's language, whatever the admin speaks.
        if (ctx.place.locale.len > 0) {
            sdk_ctx.language.locale = ctx.place.locale;
        }

        sdk_ctx.dimensions = site_dimensions.page_pairs(
            &sdk_ctx,
            ctx.place.code,
            ctx.place.chosen,
        );

        sdk_ctx.reads = ctx.reads();

        return sdk_ctx;
    }
};

/// Who is asking, as the app sees it: an app that names roles (`app.zon`'s `.roles`) sees
/// a signed-in account holding none of them as nobody.
pub fn identify(
    project: *const Project,
    app: *const App,
    arena: std.mem.Allocator,
    request: *const http.Request,
) identity_module.IdentifyError!identity_module.Identity {
    std.debug.assert(project.connection.transaction_depth == 0);
    std.debug.assert(app.spec.roles.len <= @import("../../model/app.zig").roles_max);

    const identity = try identity_module.identify_on_site(request, arena, project);

    // An account holding types of user and no staff role is somebody only in the apps one
    // of its types opens.
    if (identity.user_types.len > 0 and identity.caller == .user) {
        var reading = identity_module.context(project, arena, .system);
        const opened = user_types.opens_any(
            &reading,
            identity.user_types,
            identity.caller.user.roles,
            app.spec.name,
        ) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.Unavailable;
        };

        if (!opened) {
            return .{};
        }
    }

    if (app.spec.roles.len == 0 or identity.caller != .user) {
        return identity;
    }

    for (app.spec.roles) |name| {
        if (identity.caller.holds(name)) {
            return identity;
        }
    }

    return .{};
}

/// A browser fetching the page ahead of the visitor (a hover preload, speculation rules):
/// nobody has opened it yet.
fn prefetch(request: *const http.Request) bool {
    std.debug.assert(request.path().len > 0);

    const sec_purpose = request.header("sec-purpose") orelse "";
    const purpose = request.header("purpose") orelse "";

    return std.mem.indexOf(u8, sec_purpose, "prefetch") != null or
        std.mem.eql(u8, purpose, "prefetch");
}

/// A path on this site: one leading slash, not `//` or `/\` (which a browser reads as
/// another host), and no control characters.
fn local_path(path: []const u8) bool {
    std.debug.assert(path.len > 0);

    if (path[0] != '/') {
        return false;
    }

    if (path.len > 1 and (path[1] == '/' or path[1] == '\\')) {
        return false;
    }

    for (path) |char| {
        if (char < 0x20 or char == 0x7f) {
            return false;
        }
    }

    std.debug.assert(path[0] == '/');

    return true;
}

/// A user's custom field (`<group>.<field>`) as text, read as the system; null when the
/// field is empty or not there. What templates' `userField` and middleware's `user_field`
/// both read.
pub fn user_field_of(
    project: *const Project,
    arena: std.mem.Allocator,
    user_id: []const u8,
    path: []const u8,
) !?[]const u8 {
    std.debug.assert(user_id.len > 0);
    std.debug.assert(path.len > 0);

    var sdk_ctx = identity_module.context(project, arena, .system);
    const got = try registry.SDK.dispatch(&sdk_ctx, user_operations.Get, .{
        .user = user_id,
    });
    const document = got.document.tree(arena) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else null;
    };
    const dot = std.mem.indexOfScalar(u8, path, '.') orelse return null;

    if (document != .object) {
        return null;
    }

    const group = document.object.get(path[0..dot]) orelse return null;

    if (group != .object) {
        return null;
    }

    const data: Context.Data = .{
        .arena = arena,
        .document = group,
    };
    const text = data.getText(path[dot + 1 ..]) orelse return null;

    return if (text.len == 0) null else text;
}

test "a redirect stays on the site" {
    try std.testing.expect(local_path("/"));
    try std.testing.expect(local_path("/spaces/ada"));
    try std.testing.expect(local_path("/spaces/ada?tab=sites"));
    try std.testing.expect(!local_path("https://evil.test/"));
    try std.testing.expect(!local_path("//evil.test/"));
    try std.testing.expect(!local_path("/\\evil.test/"));
    try std.testing.expect(!local_path("spaces/ada"));
    try std.testing.expect(!local_path("/x\r\nSet-Cookie: a=1"));
}

/// A static island is cookieless, so an anonymous preload; nested ones included. A dynamic
/// tier is one request, the URL the loader will build, credentialed as it fetches.
fn write_preloads(writer: *std.Io.Writer, base: []const u8, page: *const engine.Template) !void {
    std.debug.assert(page.page_islands());
    std.debug.assert(page.kind == .page);

    for ([_][]const []const u8{ page.static_island_keys, page.static_idle_keys }) |set| {
        for (set) |key| {
            try writer.print("<link rel=\"preload\" as=\"fetch\" crossorigin " ++
                "href=\"{s}{s}{s}\">", .{ base, islands_prefix, key });
        }
    }

    for ([_][]const []const u8{ page.dynamic_eager_keys, page.dynamic_idle_keys }) |tier| {
        if (tier.len == 0) {
            continue;
        }

        try writer.print("<link rel=\"preload\" as=\"fetch\" crossorigin=\"use-credentials\" " ++
            "href=\"{s}{s}", .{ base, islands_prefix });

        if (tier.len == 1) {
            try writer.writeAll(tier[0]);
        } else {
            try writer.writeAll("?keys=");

            for (tier, 0..) |key, at| {
                if (at > 0) {
                    try writer.writeAll(",");
                }

                try writer.writeAll(key);
            }
        }

        try writer.writeAll("\">");
    }
}

/// Before any of the page's own scripts: `Publr.islands.condition(name, fn)`, where a page
/// names the browser conditions its `dynamic-if` islands wait on, with `signedIn` (Publr's
/// own hint, kept in sync with the session by the server) already there; and `whenReady`,
/// which the loader runs its conditional islands through once every script on the page
/// has run, so a condition is never judged missing only because its script came later; and
/// `refresh`, held until the loader (an async script) arrives and draws the islands again; and
/// `Publr.guess`, held the same way, so a plugin's site script registers its guesses before it.
const island_conditions =
    "<script>(()=>{{const publr=window.Publr??={{}};const islands=publr.islands??={{}};" ++
    "const conditions=islands.conditions??={{}};let ready=false;const waiting=[];" ++
    "islands.condition=(name,test)=>{{conditions[name]=test}};" ++
    "islands.whenReady=(run)=>ready?run():waiting.push(run);" ++
    "islands.refresh??=(target)=>(islands.held??=[]).push(target);" ++
    "publr.guess??=(name,guess)=>(publr.guessed??=[]).push([name,guess]);" ++
    "document.addEventListener('DOMContentLoaded',()=>{{ready=true;" ++
    "for(const run of waiting.splice(0))run()}});" ++
    "islands.condition('signedIn',()=>document.cookie.split('; ')" ++
    ".includes('{s}=1'))}})()</script>";

/// `--dev`: every placed island tinted so the boundaries are visible; a `live` one, which
/// redraws itself while the page is open, is outlined solid and labelled "live".
const island_tint = "<style>" ++
    "[data-island-kind=\"static\"] { outline: 2px dashed yellowgreen; outline-offset: 2px; " ++
    "box-shadow: inset 0 0 0 100vmax rgba(154, 205, 50, .12); }" ++
    "[data-island-kind=\"dynamic\"] { outline: 2px dashed rebeccapurple; outline-offset: 2px; " ++
    "box-shadow: inset 0 0 0 100vmax rgba(102, 51, 153, .12); }" ++
    "[data-island-kind][data-island-live] { outline-style: solid; position: relative; }" ++
    "[data-island-kind][data-island-live]::after { content: \"live\"; position: absolute; " ++
    "top: -12px; right: 12px; padding: 0 8px; border-radius: 999px; color: #fff; " ++
    "font: 500 11px/20px ui-sans-serif, system-ui, sans-serif; pointer-events: none; }" ++
    "[data-island-kind=\"static\"][data-island-live]::after { background: #6b8e23; }" ++
    "[data-island-kind=\"dynamic\"][data-island-live]::after { background: rebeccapurple; }" ++
    "</style>";

test "deps: keys are recorded once, a type read also depends on every record" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var deps: Deps = .{
        .arena = arena_state.allocator(),
        .app = "www",
    };
    deps.record_entry("abc");
    deps.record_entry("abc");
    deps.record_type("post");
    deps.record_template("layouts/base.publr");
    deps.record_asset();

    try std.testing.expectEqual(@as(usize, 5), deps.keys.items.len);
    try std.testing.expectEqualStrings("record:abc", deps.keys.items[0]);
    try std.testing.expectEqualStrings("type:post", deps.keys.items[1]);
    try std.testing.expectEqualStrings("records", deps.keys.items[2]);
    try std.testing.expectEqualStrings("template:www/layouts/base.publr", deps.keys.items[3]);
    try std.testing.expectEqualStrings("asset:www", deps.keys.items[4]);
}

test "data: scalars read as text, anything else is null" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "{\"title\":\"Hi\",\"views\":3,\"ratio\":1.5,\"on\":true,\"tags\":[\"a\"]}";
    const document = try @import("../../lib/json.zig").parse(std.json.Value, arena, text, .{});
    const data: Context.Data = .{
        .arena = arena,
        .document = document,
    };

    try std.testing.expectEqualStrings("Hi", data.getText("title").?);
    try std.testing.expectEqualStrings("3", data.getText("views").?);
    try std.testing.expectEqualStrings("1.5", data.getText("ratio").?);
    try std.testing.expectEqualStrings("true", data.getText("on").?);
    try std.testing.expect(data.getText("tags") == null);
    try std.testing.expect(data.getText("missing") == null);
}

test "data: a reference field's ids come back in order, one or many, nothing else" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "{\"one\":\"a\",\"many\":[\"b\",3,\"c\"],\"none\":7}";
    const document = try @import("../../lib/json.zig").parse(std.json.Value, arena, text, .{});
    const data: Context.Data = .{
        .arena = arena,
        .document = document,
    };

    const one = try data.getIds(arena, "one");
    try std.testing.expectEqual(@as(usize, 1), one.len);
    try std.testing.expectEqualStrings("a", one[0]);
    const many = try data.getIds(arena, "many");
    try std.testing.expectEqual(@as(usize, 2), many.len);
    try std.testing.expectEqualStrings("b", many[0]);
    try std.testing.expectEqualStrings("c", many[1]);
    try std.testing.expectEqual(@as(usize, 0), (try data.getIds(arena, "none")).len);
    try std.testing.expectEqual(@as(usize, 0), (try data.getIds(arena, "missing")).len);
}

/// A record's time as a query writes `_createdAt`: `2026-09-03T14:05:09.123Z`.
fn query_time(arena: std.mem.Allocator, ms: i64) ![]const u8 {
    std.debug.assert(ms >= 0);

    const datetimes = @import("../../lib/groq.zig").datetimes;
    var buffer: [40]u8 = undefined;
    const text = datetimes.format(&buffer, .{
        .seconds = @divFloor(ms, 1000),
        .nanoseconds = @intCast(@mod(ms, 1000) * 1_000_000),
    });

    std.debug.assert(text.len > 0);

    return arena.dupe(u8, text);
}
