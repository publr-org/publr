//! The records a `[slug]` route leaves out by its `where`, on a site in two languages: no built
//! page, a 404 at the address, not in the sitemap nor in another page's language links, and
//! that again when a record starts or stops matching.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const deps = @import("../../lib/deps.zig");
const engine = @import("../../template.zig");
const registry = @import("../registry.zig");
const build = @import("../../adapters/apps/build.zig");
const rebuild = @import("../../adapters/apps/rebuild.zig");
const route_records = @import("../../adapters/apps/route_records.zig");
const type_operations = @import("../../operations/content_type.zig");
const record_operations = @import("../../operations/record.zig");
const Json = @import("../../publr/operation.zig").Json;
const Site = @import("scenarios_language_choice.zig").Site;
const admin_adapter = @import("../../adapters/admin.zig");

const page_source =
    \\---
    \\const page = Publr.build.getEntry({
    \\  type: 'sheet',
    \\  where: 'layout != "home" && layout != "landing"',
    \\});
    \\---
    \\<html><head></head><body><h1>{page.title}</h1></body></html>
;

const landing_source =
    \\---
    \\const page = Publr.build.getEntry({ type: 'sheet', where: 'layout == "landing"' });
    \\---
    \\<html><head></head><body><h1>{page.title}</h1></body></html>
;

/// The site with one app of a home page, a `[slug]` page per record not laid out as home, and
/// one under `/landing` for those laid out so.
const Pages = struct {
    site: Site,
    program: *engine.Program,
    /// The fixture app's own templates, given back at the end.
    fixture: ?*engine.Program,
    /// Where the app's pages are built.
    folder: std.testing.TmpDir,

    fn init(pages: *Pages) !void {
        try pages.site.init(@embedFile("sandboxed_plugin_bilingual_next"));
        errdefer pages.site.deinit();

        var system = pages.site.system();

        _ = try registry.SDK.dispatch(&system, type_operations.Create, .{
            .definition = .{
                .handle = "sheet",
                .name = "Sheet",
                .public = true,
                .fields = &.{
                    .{
                        .name = "title",
                        .label = "Title",
                        .kind = "string",
                    },
                    .{
                        .name = "slug",
                        .label = "Slug",
                        .kind = "slug",
                        .dimensions = &.{"bilingual"},
                    },
                    .{
                        .name = "layout",
                        .label = "Layout",
                        .kind = "string",
                        .dimensions = &.{"bilingual"},
                    },
                },
            },
        });

        const app = pages.site.harness.app;
        var diagnostic: engine.Diagnostic = .{
            .arena = pages.arena(),
        };

        pages.fixture = app.program;
        std.debug.assert(pages.fixture != null);

        pages.program = try engine.load(std.testing.allocator, &.{
            .{
                .rel = "content/index.publr",
                .source = "<html><head></head><body><h1>Home</h1></body></html>",
            },
            .{
                .rel = "content/[slug].publr",
                .source = page_source,
            },
            .{
                .rel = "content/landing/[slug].publr",
                .source = landing_source,
            },
        }, &diagnostic, app.pages().options);
        app.program = pages.program;
        pages.folder = std.testing.tmpDir(.{});
        app.output = pages.folder.dir;
    }

    fn deinit(pages: *Pages) void {
        std.debug.assert(pages.site.harness.app.program == pages.program);

        pages.site.harness.app.program = pages.fixture;
        pages.site.harness.app.output = null;
        pages.folder.cleanup();
        pages.program.deinit();
        std.testing.allocator.destroy(pages.program);
        pages.site.deinit();
    }

    fn arena(pages: *Pages) std.mem.Allocator {
        return pages.site.harness.arena_state.allocator();
    }

    /// A live record; its slug comes from the title.
    fn publish(pages: *Pages, document: []const u8) ![]const u8 {
        std.debug.assert(document.len > 0);

        var system = pages.site.system();
        const created = try registry.SDK.dispatch(&system, record_operations.Create, .{
            .type = "sheet",
            // JSON at the edge: the document as an API caller sends it.
            .document = try Json.from_text(pages.arena(), document),
        });

        _ = try registry.SDK.dispatch(&system, record_operations.Publish, .{
            .id = created.id,
        });

        return created.id;
    }

    /// The record's document replaced and published, and what `serve` does after it.
    fn change(pages: *Pages, id: []const u8, document: []const u8) !void {
        std.debug.assert(id.len > 0);

        var system = pages.site.system();

        _ = try registry.SDK.dispatch(&system, record_operations.Save, .{
            .id = id,
            // JSON at the edge: the document as an API caller sends it.
            .document = try Json.from_text(pages.arena(), document),
        });
        _ = try registry.SDK.dispatch(&system, record_operations.Publish, .{
            .id = id,
        });

        const now_ms = sdk.context.wall_clock_ms(std.testing.io);

        rebuild.flush(&pages.site.harness.flow.project, now_ms + deps.quiet_ms + 1);
    }

    fn built(pages: *Pages, url: []const u8) ?[]const u8 {
        return build.built_page(pages.site.harness.app, pages.arena(), url);
    }

    fn status(pages: *Pages, url: []const u8) !u16 {
        const answered = try pages.site.get(url, "a=b");

        return @backingInt(answered.status);
    }

    /// Whether the sitemap has a page whose address ends in `path`.
    fn listed(pages: *Pages, path: []const u8) !bool {
        std.debug.assert(path[0] == '/');

        const folder = pages.site.harness.app.output.?;
        const limit: std.Io.Limit = .limited(1 << 20);
        const xml = try folder.readFileAlloc(std.testing.io, "sitemap.xml", pages.arena(), limit);
        const ending = try std.fmt.allocPrint(pages.arena(), "{s}</loc>", .{path});

        return std.mem.indexOf(u8, xml, ending) != null;
    }
};

test "a [slug] route's `where`: a record left out has no page, in the files, live or listed" {
    var pages: Pages = undefined;
    try pages.init();
    defer pages.deinit();

    _ = try pages.publish("{\"title\":\"Start\",\"layout\":\"home\"}");
    _ = try pages.publish("{\"title\":\"About\",\"layout\":\"plain\"}");
    // Left out in Polish only: each language is asked in its own values.
    _ = try pages.publish(
        "{\"title\":\"Terms\",\"layout\":\"plain\",\"layout@bilingual=pl\":\"home\"}",
    );

    _ = try build.build(pages.site.harness.app, &pages.site.harness.flow.project);

    for ([_][]const u8{ "/about", "/pl/about", "/terms" }) |url| {
        try std.testing.expect(pages.built(url) != null);
        try std.testing.expect(try pages.listed(url));
        try std.testing.expectEqual(@as(u16, 200), try pages.status(url));
    }

    for ([_][]const u8{ "/start", "/pl/start", "/pl/terms" }) |url| {
        try std.testing.expect(pages.built(url) == null);
        try std.testing.expect(!try pages.listed(url));
        // Asked twice: the first visit must not have built it.
        try std.testing.expectEqual(@as(u16, 404), try pages.status(url));
        try std.testing.expectEqual(@as(u16, 404), try pages.status(url));
        try std.testing.expect(pages.built(url) == null);
    }

    // A page's links in other languages name only pages that are there.
    const about = pages.built("/about").?;
    const terms = pages.built("/terms").?;

    try std.testing.expect(std.mem.indexOf(u8, about, "/pl/about\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, terms, "/pl/terms\"") == null);

    // What plugins and `site.pages` are told is the same list.
    const project = &pages.site.harness.flow.project;

    for (try build.site_pages(pages.site.harness.app, project, pages.arena())) |page| {
        try std.testing.expect(std.mem.indexOf(u8, page.address, "start") == null);
        try std.testing.expect(!std.mem.eql(u8, page.address, "/pl/terms"));
    }
}

test "a record that stops matching a route's `where` loses its page, and gets it back" {
    var pages: Pages = undefined;
    try pages.init();
    defer pages.deinit();

    const plain = "{\"title\":\"About\",\"layout\":\"plain\"}";
    const home = "{\"title\":\"About\",\"layout\":\"home\"}";
    const id = try pages.publish(plain);
    const project = &pages.site.harness.flow.project;

    _ = try build.build(pages.site.harness.app, project);
    try build.drain(project);
    try std.testing.expect(pages.built("/about") != null);

    try pages.change(id, home);

    for ([_][]const u8{ "/about", "/pl/about" }) |url| {
        try std.testing.expect(pages.built(url) == null);
        try std.testing.expect(!try pages.listed(url));
        try std.testing.expectEqual(@as(u16, 404), try pages.status(url));
    }

    // A draft decides nothing: the live record does.
    var system = pages.site.system();

    _ = try registry.SDK.dispatch(&system, record_operations.Save, .{
        .id = id,
        // JSON at the edge: the document as an API caller sends it.
        .document = try Json.from_text(pages.arena(), plain),
    });
    try std.testing.expectEqual(@as(u16, 404), try pages.status("/about"));

    try pages.change(id, plain);

    for ([_][]const u8{ "/about", "/pl/about" }) |url| {
        try std.testing.expect(try pages.listed(url));
        try std.testing.expectEqual(@as(u16, 200), try pages.status(url));
        try std.testing.expect(pages.built(url) != null);
    }
}

/// Whether the page shows `address` before a slug's input.
fn shows(body: []const u8, address: []const u8) bool {
    std.debug.assert(address.len > 0);

    var buffer: [128]u8 = undefined;
    const leading = std.fmt.bufPrint(&buffer, ">{s}</span>", .{address}) catch unreachable;

    return std.mem.indexOf(u8, body, leading) != null;
}

test "the editor's address is the page the templates have for the record, in each language" {
    var pages: Pages = undefined;
    try pages.init();
    defer pages.deinit();

    var system = pages.site.system();
    var flow: admin_adapter.Flow = .{
        .inner = undefined,
    };

    try registry.SDK.bootstrap(&system);
    flow.inner.init(pages.site.harness.flow.project, pages.arena());

    const account = "email=ada%40example.com&display_name=Ada&password=correct+horse+battery";

    _ = try flow.call("POST", "/admin/setup", account);
    pages.site.host.request_begin();
    defer pages.site.host.request_end();

    const Case = struct {
        document: []const u8,
        main: []const u8,
        polish: []const u8,
    };
    const cases = [_]Case{
        .{
            .document = "{\"title\":\"About\",\"layout\":\"plain\"}",
            .main = "http://h/",
            .polish = "http://h/pl/",
        },
        .{
            .document = "{\"title\":\"Start\",\"layout\":\"home\"}",
            .main = "",
            .polish = "",
        },
        .{
            .document = "{\"title\":\"Terms\",\"layout\":\"plain\"," ++
                "\"layout@bilingual=pl\":\"home\"}",
            .main = "http://h/",
            .polish = "",
        },
        .{
            .document = "{\"title\":\"Offer\",\"layout\":\"landing\"}",
            .main = "http://h/landing/",
            .polish = "http://h/pl/landing/",
        },
    };

    for (cases) |case| {
        const id = try pages.publish(case.document);
        const path = try std.fmt.allocPrint(pages.arena(), "/admin/content/{s}", .{id});
        const answered = try flow.call("GET", path, "");

        try std.testing.expectEqual(.ok, answered.status);

        for ([_][]const u8{
            "http://h/",         "http://h/pl/",
            "http://h/landing/", "http://h/pl/landing/",
        }) |address| {
            const wanted = std.mem.eql(u8, address, case.main) or
                std.mem.eql(u8, address, case.polish);

            try std.testing.expectEqual(wanted, shows(answered.body, address));
        }
    }

    // One not saved yet, with nothing in it: where the first route that keeps it has it.
    const fresh = try flow.call("GET", "/admin/content/new?type=sheet", "");

    try std.testing.expect(shows(fresh.body, "http://h/"));
    try std.testing.expect(!shows(fresh.body, "http://h/landing/"));

    // A save that moves the record's page answers with the new address.
    const id = try pages.publish("{\"title\":\"Moved\",\"layout\":\"plain\"}");
    const save = try std.fmt.allocPrint(pages.arena(), "/admin/content/{s}/save", .{id});
    const form = try std.fmt.allocPrint(
        pages.arena(),
        "csrf={s}&expected_version=2&title=Moved&slug=moved&layout=landing",
        .{flow.csrf_of(fresh.body)},
    );
    const saved = try flow.post_fragment(save, form, "json");
    const told = "{\"field\":\"slug\",\"before\":\"http://h/landing/\",\"after\":\"\"}";

    try std.testing.expect(std.mem.indexOf(u8, saved.body, told) != null);

    // The preview goes to that page too, and shows a record no route has a page for.
    const preview = try flow.call("GET", try std.fmt.allocPrint(
        pages.arena(),
        "/admin/preview/{s}",
        .{id},
    ), "");

    try std.testing.expect(std.mem.indexOf(u8, preview.body, "/site/landing/moved\"") != null);
}

test "a condition a route cannot use fails the load, naming the template and why" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][3][]const u8{
        .{ "content/[slug].publr", "{ type: 'sheet', where: 'layout !=' }", "layout !=" },
        .{ "content/[slug].publr", "{ type: 'sheet', where: 'up->x' }", "own fields only" },
        .{ "content/[slug].publr", "{ type: 'sheet', where: 'a' + 'b' }", "as one text" },
        .{ "content/index.publr", "{ type: 'sheet', where: 'a == 1' }", "a [slug] page" },
    }) |case| {
        var diagnostic: engine.Diagnostic = .{
            .arena = arena,
        };
        const source = try std.fmt.allocPrint(
            arena,
            "---\nconst page = Publr.build.getEntry({s});\n---\n<p>{{page.title}}</p>",
            .{case[1]},
        );

        try std.testing.expectError(error.Unsupported, engine.load(std.testing.allocator, &.{.{
            .rel = case[0],
            .source = source,
        }}, &diagnostic, .{
            .condition_problem = route_records.problem_of,
        }));
        try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, case[0]) != null);
        try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, case[2]) != null);
    }
}

test "the condition may stand in a helper the page calls" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var diagnostic: engine.Diagnostic = .{
        .arena = arena_state.allocator(),
    };
    const program = try engine.load(std.testing.allocator, &.{
        .{
            .rel = "lib/read.js",
            .source = "export const sheet = () => Publr.build.getEntry({ type: 'sheet', " ++
                "where: 'layout != \"home\"' });",
        },
        .{
            .rel = "content/[slug].publr",
            .source = "---\nimport { sheet } from '../lib/read.js';\nconst page = sheet();\n" ++
                "---\n<p>{page.title}</p>",
        },
    }, &diagnostic, .{});
    defer {
        program.deinit();
        std.testing.allocator.destroy(program);
    }

    for (program.templates) |*template| {
        if (template.kind == .page) {
            try std.testing.expectEqualStrings("sheet", template.entry.?.type_id);
            try std.testing.expectEqualStrings("layout != \"home\"", template.entry.?.where.?);
        }
    }
}
