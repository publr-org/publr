//! The page a record has on the site, found where it is decided: in the `[slug]` routes of the
//! apps' templates, each reading a type with `getEntry` and leaving out what its `where` says.
//! The editor's address, the previews and the review pages all ask here.
const std = @import("std");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const model = @import("../../model.zig");
const engine = @import("../../template.zig");
const groq = @import("../../lib/groq.zig");
const files = @import("design/files.zig");
const fields = @import("fields.zig");
const type_pages = @import("types.zig");
const route_records = @import("../apps/route_records.zig");
const site_dimensions = @import("../../operations/dimensions.zig");
const record_operations = @import("../../operations/record.zig");
const term_operations = @import("../../operations/term.zig");
const query_documents = @import("../../operations/record/query_dataset/documents.zig");
const App = @import("../apps/state.zig").App;
const Project = @import("../../server/project.zig").Project;

const Error = admin.Error;
const Session = admin.Session;
const Columns = query_documents.Columns;

/// A `[slug]` route, in its app.
pub const Page = struct {
    app: *const App,
    route: *const engine.Route,
};

/// The record (or term) a page is looked for.
pub const Asked = struct {
    /// Its type, or its taxonomy.
    handle: []const u8,
    term: bool = false,
    /// Its own app, whose pages come first.
    app: ?[]const u8 = null,
    /// Empty for one not saved yet.
    id: []const u8 = "",
    /// Read in place of the saved record: a new one's values, a scheduled version's.
    document: ?std.json.Value = null,
    /// The type's fields, to read `document` in a language.
    fields: []const model.field.Def = &.{},
};

/// The routes with a page for records of `handle`, `app_name`'s first, then the other apps' in
/// their order.
pub fn pages_of(
    project: *const Project,
    arena: std.mem.Allocator,
    app_name: ?[]const u8,
    handle: []const u8,
) error{OutOfMemory}![]const Page {
    std.debug.assert(handle.len > 0);
    std.debug.assert(project.apps.len <= 1024);

    var pages: std.ArrayList(Page) = .empty;
    const own = if (app_name) |name| project.find(name) else null;

    if (own) |app| {
        try add_pages(arena, &pages, app, handle);
    }

    for (project.apps) |*app| {
        const first = if (own) |one| std.mem.eql(u8, one.spec.name, app.spec.name) else false;

        if (!first) {
            try add_pages(arena, &pages, app, handle);
        }
    }

    return pages.items;
}

fn add_pages(
    arena: std.mem.Allocator,
    pages: *std.ArrayList(Page),
    app: *const App,
    handle: []const u8,
) error{OutOfMemory}!void {
    std.debug.assert(handle.len > 0);

    const program = app.program orelse return;

    std.debug.assert(program.templates.len > 0);

    for (program.routes) |*route| {
        const read = files.shown_type(app, route) orelse continue;

        if (std.mem.eql(u8, read, handle)) {
            try pages.append(arena, .{
                .app = app,
                .route = route,
            });
        }
    }
}

/// The page the site has for the record in the language `code` (empty for the main one), or
/// will have once what is saved is published: the first route whose `where` keeps it. Null when
/// no route has one, or the record is held back in that language.
pub fn page_in(session: *Session, asked: Asked, code: []const u8) Error!?Page {
    std.debug.assert(session.signed_in());

    const pages = try pages_of(session.project, session.arena, asked.app, asked.handle);

    return if (pages.len == 0) null else kept_in(session, asked, pages, code);
}

/// The page a preview draws the record on: the one the site has for it, else the type's first,
/// as a preview shows a record its route leaves out all the same.
pub fn previewed(session: *Session, asked: Asked, code: []const u8) Error!?Page {
    std.debug.assert(session.signed_in());

    const pages = try pages_of(session.project, session.arena, asked.app, asked.handle);

    if (pages.len < 2) {
        return if (pages.len == 0) null else pages[0];
    }

    return try kept_in(session, asked, pages, code) orelse pages[0];
}

fn kept_in(session: *Session, asked: Asked, pages: []const Page, code: []const u8) Error!?Page {
    std.debug.assert(pages.len > 0);

    const document = try document_in(session, asked, code) orelse return null;

    for (pages) |page| {
        const template = &page.app.pages().templates[page.route.template];
        // Dropped error: said by `keeps`; without an answer no address is shown.
        const shows = route_records.keeps(session.arena, template, document) catch |err| {
            if (err == error.OutOfMemory) {
                return error.OutOfMemory;
            }

            continue;
        };

        if (shows) {
            return page;
        }
    }

    return null;
}

/// The record as a route's condition reads it, in the language `code`: its edit copy, or what
/// `asked.document` holds. Null when it is not there in that language.
fn document_in(session: *Session, asked: Asked, code: []const u8) Error!?groq.Value {
    std.debug.assert(asked.handle.len > 0);

    const arena = session.arena;
    var ctx = session.ctx;

    ctx.preview = true;

    const language = site_dimensions.asked_in(&ctx, code);

    if (asked.id.len == 0 or asked.document != null) {
        const given = asked.document orelse std.json.Value{
            .object = .empty,
        };
        const read = try model.dimension.resolve.resolve(
            arena,
            asked.fields,
            given,
            language.pairs,
        );
        const columns: Columns = .{
            .id = if (asked.id.len > 0) asked.id else "new",
            .type = asked.handle,
            .created_at = ctx.now_ms,
            .updated_at = ctx.now_ms,
        };

        return query_documents.document_of_value(
            arena,
            columns,
            try query_documents.value_copied(arena, read),
        ) catch error.OutOfMemory;
    }

    const got = if (asked.term) term: {
        const found = registry.SDK.dispatch(&ctx, term_operations.Get, .{
            .id = asked.id,
            .dimensions = language,
        }) catch |err| return none_of(err);

        break :term .{ found.term, found.document };
    } else record: {
        const found = registry.SDK.dispatch(&ctx, record_operations.Get, .{
            .id = asked.id,
            .dimensions = language,
        }) catch |err| return none_of(err);

        break :record .{ found.record, found.document };
    };
    const row = got[0];

    return query_documents.document_of(arena, .{
        .id = row.id,
        .type = row.type,
        .created_at = row.created_at,
        .updated_at = row.updated_at,
        .status = row.status,
    }, got[1]) catch error.OutOfMemory;
}

/// A record held back in a language is not found there: it has no page in it.
fn none_of(err: anyerror) Error!?groq.Value {
    std.debug.assert(@errorName(err).len > 0);

    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// The addresses around the record's slug, one per language, the main one first with an empty
/// code: `https://site/pl/posts/` and what follows the slug. Empty texts where the record has
/// no page.
pub fn addresses_of(session: *Session, asked: Asked) Error![]const fields.SlugAddress {
    std.debug.assert(asked.handle.len > 0);
    std.debug.assert(session.signed_in());

    const arena = session.arena;
    const listed = site_dimensions.addressed_values(&session.ctx) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else &.{};
    };

    if (listed.len == 0) {
        const only = try arena.alloc(fields.SlugAddress, 1);

        only[0] = try address_in(session, asked, "", "");

        return only;
    }

    const out = try arena.alloc(fields.SlugAddress, listed.len);

    for (listed, out) |value, *entry| {
        entry.* = if (value.main)
            try address_in(session, asked, "", "")
        else
            try address_in(session, asked, value.code, value.address);
    }

    return out;
}

fn address_in(
    session: *Session,
    asked: Asked,
    code: []const u8,
    language_path: []const u8,
) Error!fields.SlugAddress {
    std.debug.assert(language_path.len == 0 or language_path[0] == '/');

    const page = try page_in(session, asked, code) orelse return .{
        .code = code,
    };
    const around = around_slug(page.route.pattern);

    return .{
        .code = code,
        .before = try std.mem.concat(session.arena, u8, &.{
            try url_of(session, page.app),
            language_path,
            around[0],
        }),
        .after = around[1],
    };
}

/// A `[slug]` pattern's parts before and after the slug: `/posts/` and nothing.
fn around_slug(pattern: []const u8) [2][]const u8 {
    std.debug.assert(pattern.len > 0 and pattern[0] == '/');

    const start = std.mem.indexOfScalar(u8, pattern, ':').?;
    const end = std.mem.indexOfScalarPos(u8, pattern, start, '/') orelse pattern.len;

    std.debug.assert(start < end);

    return .{ pattern[0..start], pattern[end..] };
}

/// Where the app's pages open from the admin: under this host for a path mount, at the
/// app's own address for a subdomain.
pub fn url_of(session: *const Session, app: *const App) Error![]const u8 {
    std.debug.assert(session.signed_in());
    std.debug.assert(app.url.len > 0);

    if (app.own_host()) {
        return app.url;
    }

    return std.mem.concat(session.arena, u8, &.{
        try type_pages.host_url_of(session),
        app.base(),
    });
}

/// `page`'s address for `slug` inside the project: its app's mount and the route's path (`new`
/// for a record not given a slug yet).
pub fn path_of(
    project: *const Project,
    arena: std.mem.Allocator,
    page: Page,
    slug: ?[]const u8,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(slug == null or slug.?.len > 0);

    const base = page.app.base();
    const mount = base[@min(project.admin_path().len, base.len)..];
    const path = engine.routes.substitute(arena, page.route.pattern, slug orelse "new") catch {
        return error.OutOfMemory;
    };

    return std.mem.concat(arena, u8, &.{ mount, path });
}

/// `path_of` the first page for the type `handle`, or null when no app has one.
pub fn first_path(
    project: *const Project,
    arena: std.mem.Allocator,
    handle: []const u8,
    slug: ?[]const u8,
) error{OutOfMemory}!?[]const u8 {
    std.debug.assert(handle.len > 0);

    const pages = try pages_of(project, arena, null, handle);

    return if (pages.len == 0) null else try path_of(project, arena, pages[0], slug);
}

test "a pattern's parts around its slug" {
    const plain = around_slug("/posts/:slug");
    const deep = around_slug("/posts/:slug/gallery");
    const root = around_slug("/:slug");

    try std.testing.expectEqualStrings("/posts/", plain[0]);
    try std.testing.expectEqualStrings("", plain[1]);
    try std.testing.expectEqualStrings("/posts/", deep[0]);
    try std.testing.expectEqualStrings("/gallery", deep[1]);
    try std.testing.expectEqualStrings("/", root[0]);
}
