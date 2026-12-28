//! The template engine: an app of `.publr` templates read into a tree, with the route
//! table its `content/` tree declares and the islands its call sites declare, rendered
//! against a context the host supplies. Pure: no database, no HTTP.

const std = @import("std");
pub const ast = @import("template/ast.zig");
pub const compile = @import("template/compile.zig");
pub const render = @import("template/render.zig");
pub const routes = @import("template/routes.zig");
pub const impact = @import("template/impact.zig");
pub const imports = @import("template/imports.zig");
pub const regions = @import("template/regions.zig");
pub const overrides = @import("template/overrides.zig");
pub const markdown_page = @import("template/markdown_page.zig");

pub const Template = ast.Template;
pub const Options = compile.Options;
pub const File = compile.File;
pub const PjsxComponent = compile.PjsxComponent;
pub const PjsxProp = compile.PjsxProp;
pub const Prop = render.Prop;
pub const Renderer = render.Renderer;
pub const Engine = @import("template/javascript/engine.zig").Engine;
pub const PjsxRender = render.PjsxRender;
pub const PjsxPage = render.PjsxPage;
pub const Held = @import("template/held.zig").Held;
pub const Route = routes.Route;
pub const RouteKind = routes.RouteKind;
pub const Match = routes.Match;
pub const route_pattern = routes.route_pattern;
pub const page_types = @import("template/page_types.zig");
pub const route_kind = routes.route_kind;
pub const match_pattern = routes.match_pattern;
pub const substitute = routes.substitute;

pub const templates_max: u32 = 512;
pub const source_bytes_max: u32 = 1 << 20;
pub const islands_max: u32 = compile.islands_max;
pub const props_max: u32 = compile.props_max;
pub const nesting_max: u32 = compile.nesting_max;

/// Whether an app-relative path is one the engine reads: a template, a script module, or
/// a Markdown page under `content/` (a `.md` elsewhere, a README, is not).
pub fn is_source(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".publr") or std.mem.endsWith(u8, path, ".js") or
        (std.mem.endsWith(u8, path, ".ts") and !std.mem.endsWith(u8, path, ".d.ts")) or
        compile.is_markdown_page(path);
}

/// One template as the app provides it, before it is read.
pub const Source = struct {
    /// App-relative, forward slashes: "content/posts/[slug].publr".
    rel: []const u8,
    source: []const u8,
    origin: Template.Origin = .app,
};

pub const Island = struct {
    /// The fragment's name under /_islands/: "<component>" or "<component>-<props hash>".
    key: []const u8,
    template: u32,
    /// The call site's literal props.
    props: []const Prop,
    /// Rendered per request; else built once to a file and shared.
    dynamic: bool,
    /// How long a consumer may reuse the fragment; 0 revalidates every time.
    max_age: u32,
};

pub const LoadError = error{ NoPages, Unsupported, TooManyTemplates, SourceTooLong } ||
    std.mem.Allocator.Error || std.Io.Writer.Error;

/// The loaded app. Everything in it lives in `arena`; `deinit` frees it all.
pub const Program = struct {
    arena_state: std.heap.ArenaAllocator,
    /// The QuickJS runtime its templates were compiled on and render on, kept with it.
    engine: *Engine,
    gpa: std.mem.Allocator,
    templates: []Template,
    /// Static before dynamic before catch-all, then by pattern.
    routes: []const Route,
    islands: []const Island,
    /// content/404.publr, rendered for every unmatched path.
    error_404: ?u32,
    /// Every utility class the templates name, sorted, once each.
    classes: []const []const u8,
    options: Options,

    pub fn deinit(program: *Program) void {
        std.debug.assert(program.engine.prelude.len > 0);

        program.engine.deinit();
        program.gpa.destroy(program.engine);
        program.arena_state.deinit();
    }

    pub fn arena(program: *Program) std.mem.Allocator {
        return program.arena_state.allocator();
    }

    /// The template at this app-relative path, if any.
    pub fn find(program: *const Program, rel: []const u8) ?u32 {
        std.debug.assert(rel.len > 0);
        std.debug.assert(program.templates.len <= templates_max);

        for (program.templates, 0..) |template, index| {
            if (std.mem.eql(u8, template.rel, rel)) {
                return @intCast(index);
            }
        }

        return null;
    }

    pub fn find_island(program: *const Program, key: []const u8) ?*const Island {
        std.debug.assert(program.islands.len <= islands_max);

        for (program.islands) |*island| {
            if (std.mem.eql(u8, island.key, key)) {
                return island;
            }
        }

        return null;
    }

    /// The first route matching `path`, in table order: literal segments match
    /// literally, `:name` any non-empty segment, `*` the rest.
    pub fn match(program: *const Program, path: []const u8) ?Match {
        std.debug.assert(program.routes.len <= templates_max);

        for (program.routes) |*route| {
            if (match_pattern(route.pattern, path)) |slug| {
                return .{
                    .route = route,
                    .slug = slug,
                };
            }
        }

        return null;
    }
};

/// Where a refusal's message goes: the caller's allocator, and the message naming the
/// template and the construct once `load` has refused.
pub const Diagnostic = struct {
    arena: std.mem.Allocator,
    message: []const u8 = "",
};

/// Reads every source, compiles them all, and builds the tables. `sources` and
/// everything they point at are copied into the app's own arena.
pub fn load(
    gpa: std.mem.Allocator,
    sources: []const Source,
    diagnostic: *Diagnostic,
    options: Options,
) LoadError!*Program {
    if (options.pjsx.len > templates_max) {
        return error.TooManyTemplates;
    }

    if (sources.len > templates_max) {
        diagnostic.message = "more templates than an app may hold";

        return error.TooManyTemplates;
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    const engine = try gpa.create(Engine);
    errdefer gpa.destroy(engine);
    engine.* = try Engine.init(gpa);
    errdefer engine.deinit();

    const templates = try copy_sources(arena, sources, diagnostic);
    var context: compile.Context = .{
        .arena = arena,
        .templates = templates,
        .engine = engine,
        .options = options,
    };

    for (templates, 0..) |_, index| {
        context.compile(@intCast(index)) catch |err| {
            if (err == error.Unsupported) {
                diagnostic.message = try diagnostic.arena.dupe(u8, context.failure);
            }

            return err;
        };
    }

    // Everything the app's arena will hold is allocated before the arena's state is
    // copied into the app: a copy taken mid-initializer would not know the chunks the
    // later allocations add, and `deinit` would leak them.
    const table = try route_table(arena, templates);

    if (table.routes.len == 0) {
        diagnostic.message = "no routable content/*.publr pages in the app";
        return error.NoPages;
    }

    const islands = try islands_of(arena, context.islands.items);
    const classes = try classes_of(arena, templates);
    const program = try gpa.create(Program);

    program.* = .{
        .arena_state = arena_state,
        .engine = engine,
        .gpa = gpa,
        .templates = templates,
        .routes = table.routes,
        .islands = islands,
        .error_404 = table.error_404,
        .classes = classes,
        .options = options,
    };

    std.debug.assert(program.templates.len == sources.len);

    return program;
}

fn copy_sources(
    arena: std.mem.Allocator,
    sources: []const Source,
    diagnostic: *Diagnostic,
) LoadError![]Template {
    std.debug.assert(sources.len <= templates_max);

    const templates = try arena.alloc(Template, sources.len);
    var has_page = false;

    for (sources, templates) |item, *template| {
        if (item.rel.len == 0 or item.rel.len > routes.pattern_len_max - 32 or
            !is_source(item.rel) or item.rel[0] == '/')
        {
            diagnostic.message = "template paths must be relative .publr paths " ++
                "within the route limit";
            return error.Unsupported;
        }
        // One leading `../` names a template outside the app, by its folder and path.
        const outside = std.mem.startsWith(u8, item.rel, imports.outside_prefix);
        const inside = if (outside) item.rel[imports.outside_prefix.len..] else item.rel;
        var segments = std.mem.splitScalar(u8, inside, '/');
        while (segments.next()) |segment| {
            if (segment.len == 0 or std.mem.eql(u8, segment, ".") or
                std.mem.eql(u8, segment, "..") or std.mem.eql(u8, segment, ".publr") or
                (outside and std.mem.indexOfScalar(u8, inside, '/') == null))
            {
                diagnostic.message = "template paths must have nonempty names " ++
                    "without . or .. segments, but for one leading ../<folder>/";
                return error.Unsupported;
            }
        }
        if (item.source.len > source_bytes_max) {
            diagnostic.message = try std.fmt.allocPrint(
                diagnostic.arena,
                "{s} is longer than a template may be",
                .{item.rel},
            );

            return error.SourceTooLong;
        }

        const is_markdown = compile.is_markdown_page(item.rel);
        const is_module = !is_markdown and !std.mem.endsWith(u8, item.rel, ".publr");
        const is_page = !is_module and std.mem.startsWith(u8, item.rel, "content/");
        const source_text = if (is_markdown)
            try markdown_source(arena, item, diagnostic)
        else
            try arena.dupe(u8, item.source);
        has_page = has_page or is_page;
        template.* = .{
            .rel = try arena.dupe(u8, item.rel),
            .source = source_text,
            .kind = if (is_module) .module else if (is_page) .page else .layout,
            .origin = item.origin,
        };
    }

    std.mem.sort(Template, templates, {}, template_less_than);

    if (!has_page) {
        diagnostic.message = "no content/*.publr in the app";

        return error.NoPages;
    }

    return templates;
}

/// A Markdown page's `.publr` source; a refusal names the page.
fn markdown_source(
    arena: std.mem.Allocator,
    item: Source,
    diagnostic: *Diagnostic,
) LoadError![]const u8 {
    std.debug.assert(compile.is_markdown_page(item.rel));

    const result = markdown_page.translate(arena, item.rel, item.source) catch |err| {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Unsupported,
        };
    };

    switch (result) {
        .source => |text| return text,
        .refused => |reason| {
            diagnostic.message = try std.fmt.allocPrint(
                diagnostic.arena,
                "{s}: {s}",
                .{ item.rel, reason },
            );
            return error.Unsupported;
        },
    }
}

const RouteTable = struct {
    routes: []const Route,
    error_404: ?u32,
};

fn route_table(arena: std.mem.Allocator, templates: []const Template) LoadError!RouteTable {
    std.debug.assert(templates.len <= templates_max);

    var list: std.ArrayList(Route) = .empty;
    var error_404: ?u32 = null;

    for (templates, 0..) |template, index| {
        if (template.kind != .page) {
            continue;
        }

        if (is_error_page(template.rel)) {
            if (std.mem.startsWith(u8, basename_of(template.rel), "404.")) {
                error_404 = @intCast(index);
            }

            continue;
        }

        const pattern = try route_pattern(arena, template.rel);

        try list.append(arena, .{
            .pattern = pattern,
            .kind = route_kind(pattern),
            .template = @intCast(index),
            .live = template.dynamic,
            .isr = template.isr,
        });
    }

    std.mem.sort(Route, list.items, {}, routes.route_less_than);

    return .{
        .routes = list.items,
        .error_404 = error_404,
    };
}

fn islands_of(arena: std.mem.Allocator, uses: []const compile.IslandUse) LoadError![]const Island {
    std.debug.assert(uses.len <= islands_max);

    const islands = try arena.alloc(Island, uses.len);

    for (uses, islands) |use, *island| {
        const props = try arena.alloc(Prop, use.props.len);

        for (use.props, props) |arg, *prop| {
            prop.* = .{
                .name = arg.name,
                .value = arg.value.literal,
            };
        }

        island.* = .{
            .key = use.key,
            .template = use.template,
            .props = props,
            .dynamic = use.dynamic,
            .max_age = use.max_age,
        };
    }

    return islands;
}

fn classes_of(arena: std.mem.Allocator, templates: []const Template) LoadError![]const []const u8 {
    std.debug.assert(templates.len <= templates_max);

    var all: std.ArrayList([]const u8) = .empty;

    for (templates) |template| {
        try all.appendSlice(arena, template.classes);
    }

    std.mem.sort([]const u8, all.items, {}, compile.string_less_than);

    var classes: std.ArrayList([]const u8) = .empty;
    var previous: []const u8 = "";

    for (all.items) |class| {
        if (std.mem.eql(u8, class, previous)) {
            continue;
        }

        try classes.append(arena, class);
        previous = class;
    }

    std.debug.assert(classes.items.len <= all.items.len);

    return classes.items;
}

fn template_less_than(_: void, left: Template, right: Template) bool {
    return std.mem.lessThan(u8, left.rel, right.rel);
}

fn basename_of(rel: []const u8) []const u8 {
    std.debug.assert(rel.len > 0);

    return rel[(std.mem.lastIndexOfScalar(u8, rel, '/') orelse 0) + 1 ..];
}

/// `404.publr` or `500.publr`, or the same in Markdown.
fn is_error_page(rel: []const u8) bool {
    const basename = basename_of(rel);
    const pages = [_][]const u8{ "404.publr", "500.publr", "404.md", "500.md" };

    std.debug.assert(basename.len > 0);

    for (pages) |page| {
        if (std.mem.eql(u8, basename, page)) {
            return true;
        }
    }

    return false;
}

// ---- tests -------------------------------------------------------------------------

const testing = std.testing;
const tree_writer = @import("publr/json_tree_writer.zig");

test {
    testing.refAllDecls(@This());
    _ = @import("template/blocks.zig");
    _ = @import("template/components.zig");
    _ = @import("template/expression.zig");
    _ = @import("template/imported.zig");
    _ = @import("template/held.zig");
    _ = @import("template/markup.zig");
    _ = @import("template/javascript/vm.zig");
    _ = @import("template/javascript/engine.zig");
    _ = @import("template/javascript/calls.zig");
    _ = @import("template/javascript/reads.zig");
}

test "JavaScript renders the seeded marketing components without client code" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const program = try load_test(&.{
        source("components/dots.publr", @embedFile("template/javascript/fixtures/DotField.publr")),
        source("components/orbit.publr", @embedFile("template/javascript/fixtures/Orbit.publr")),
        source(
            "components/graph.publr",
            @embedFile("template/javascript/fixtures/DependencyGraph.publr"),
        ),
        source("content/index.publr",
            \\---
            \\import Dots from '../components/dots.publr';
            \\import Orbit from '../components/orbit.publr';
            \\import Graph from '../components/graph.publr';
            \\---
            \\<Dots seed={7919} corner="right" /><Orbit class="hero" /><Graph />
        ),
    }, .{});
    defer destroy(program);
    const ctx: TestContext = .{
        .arena = arena,
    };
    const index = program.find("content/index.publr").?;
    const first = try render_test(arena, program, index, &ctx);
    const second = try render_test(arena, program, index, &ctx);
    try testing.expectEqualStrings(first, second);
    try testing.expect(contains(first, "viewBox=\"0 0 672 336\""));
    try testing.expect(contains(first, "cx=\"418.26\" cy=\"348.98\""));
    try testing.expect(contains(first, "2 of 4 pages updated"));
    try testing.expect(!contains(first, "<script"));
    try testing.expect(!program.templates[index].dynamic);
}

test "JavaScript keeps lexical helpers, operand semantics, structured props and escaping" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const program = try load_test(&.{source("content/index.publr",
        \\---
        \\const rows = [{ text: '<hello>', number: 1.25 }, { text: '&bye', number: 2.5 }];
        \\const hot = new Set([1]);
        \\const label = (index) => hot.has(index) ? 'hot' : 'cold';
        \\---
        \\<svg>{rows.map((row, index) => (
        \\  <text x={row.number} data-state={label(index)}>{row.text}</text>
        \\))}</svg>
        \\<p>{'' || 'fallback'}{false && <b>hidden</b>}</p>
    )}, .{});
    defer destroy(program);
    const ctx: TestContext = .{
        .arena = arena,
    };
    const html = try render_test(arena, program, program.find("content/index.publr").?, &ctx);
    try testing.expect(contains(html, "<text x=\"1.25\" data-state=\"cold\">&lt;hello&gt;</text>"));
    try testing.expect(contains(html, "<text x=\"2.5\" data-state=\"hot\">&amp;bye</text>"));
    try testing.expect(contains(html, "<p>fallback</p>"));
}

test "JavaScript data reads use the host and retain conservative impact" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const program = try load_test(&.{source("content/index.publr",
        \\---
        \\const type = 'post';
        \\const posts = Publr.build.getCollection({ type });
        \\const titles = posts.map(post => post.title.toUpperCase());
        \\const rows = posts[0].rows.map(row => row.content.toUpperCase());
        \\---
        \\<ul>{titles.map(title => <li>{title}</li>)}</ul>
        \\<p>{rows.join(',')}</p>
    )}, .{});
    defer destroy(program);
    var templates: std.ArrayList([]const u8) = .empty;
    const ctx: TestContext = .{
        .arena = arena,
        .templates = &templates,
    };
    const html = try render_test(arena, program, program.find("content/index.publr").?, &ctx);
    try testing.expect(contains(html, "SECOND &lt;POST&gt;"));
    try testing.expect(contains(html, "ALPHA,BETA"));
    try testing.expectEqual(@as(usize, 1), templates.items.len);
    try testing.expectEqual(@as(usize, 1), (try impact.of(arena, program, "post")).pages.len);
}

test "JavaScript: a repeater's rows are their fields, and a read's result is indexed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const program = try load_test(&.{source("content/index.publr",
        \\---
        \\const first = Publr.build.getCollection({ type: 'post' })[0];
        \\const rest = Publr.build.getCollection({ type: 'post' }).slice(1);
        \\const rows = first.rows.map(row => row.content + '=' + (row.data === undefined));
        \\---
        \\<p>{first.title}|{rest.length}|{rows.join(',')}</p>
    )}, .{});
    defer destroy(program);
    const ctx: TestContext = .{
        .arena = arena,
    };
    const html = try render_test(arena, program, program.find("content/index.publr").?, &ctx);
    try testing.expect(contains(html, "<p>Second &lt;post&gt;|1|alpha=true,beta=true</p>"));
}

test "JavaScript passes props of every kind between components, written or computed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const program = try load_test(&.{
        source(
            "content/index.publr",
            fenced("import Card from '../components/card.publr';", "<Card count={7} />"),
        ),
        source("components/card.publr",
            \\---
            \\import Label from './label.publr';
            \\const {count} = props;
            \\const values = [count, count + 1];
            \\---
            \\<p>{typeof count}:{values.map(number => <Label text={`#${number}`} />)}</p>
        ),
        source("components/label.publr", "<b>{props.text}</b>"),
    }, .{});
    defer destroy(program);
    const ctx: TestContext = .{
        .arena = arena,
    };
    const html = try render_test(arena, program, program.find("content/index.publr").?, &ctx);
    try testing.expect(contains(html, "<p>number:<b>#7</b><b>#8</b></p>"));
}

test "static JavaScript cannot reach request data through an alias" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const program = try load_test(&.{source("content/index.publr",
        \\---
        \\const api = Publr;
        \\const email = api.request.session;
        \\---
        \\<p>{email}</p>
    )}, .{});
    defer destroy(program);
    const ctx: TestContext = .{
        .arena = arena,
        .email = "private@example.com",
    };
    try testing.expectError(
        error.StaticRequestAccess,
        render_test(arena, program, program.find("content/index.publr").?, &ctx),
    );
}

test "a helper module reads through Publr, as the template that calls it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const program = try load_test(&.{
        source("lib/post.js",
            \\export const latest = () => Publr.build.getCollection({ type: 'post' });
            \\export const post = () => Publr.build.getEntry({ type: 'post' });
            \\export const language = Publr.build.locale();
        ),
        source("lib/person.js", "export const email = () => Publr.request.session?.email;"),
        source("lib/all.js", "export * from './post.js';"),
        source("content/index.publr",
            \\---
            \\import { latest, language } from '../lib/all.js';
            \\---
            \\<ul lang={language}>{latest().map((one) => <li>{one.slug}</li>)}</ul>
        ),
        source("content/[slug].publr",
            \\---
            \\import { post } from '../lib/all.js';
            \\---
            \\<h1>{post().slug}</h1>
        ),
        source("content/me.dynamic.publr",
            \\---
            \\import { email } from '../lib/person.js';
            \\---
            \\<p>{email()}</p>
        ),
        source("content/me-built.publr",
            \\---
            \\import { email } from '../lib/person.js';
            \\---
            \\<p>{email()}</p>
        ),
    }, .{});
    defer destroy(program);
    const ctx: TestContext = .{
        .arena = arena,
        .slug = "first",
        .email = "ada@example.com",
    };
    const list = try render_test(arena, program, program.find("content/index.publr").?, &ctx);

    try testing.expect(contains(list, "<li>first</li>"));

    // The build makes the page for each record the helper reads there, not of the type
    // `content/[slug].publr` names by its place.
    const page = program.find("content/[slug].publr").?;

    try testing.expectEqualStrings("post", program.templates[page].entry.?.type_id);
    try testing.expect(contains(try render_test(arena, program, page, &ctx), "<h1>first</h1>"));

    const mine = program.find("content/me.dynamic.publr").?;

    try testing.expect(contains(try render_test(arena, program, mine, &ctx), "ada@example.com"));

    // Refused where it runs, as an alias is.
    try testing.expectError(
        error.StaticRequestAccess,
        render_test(arena, program, program.find("content/me-built.publr").?, &ctx),
    );
}

test "a helper module names only what Publr has, and the type it reads" {
    const page = "---\nimport { read } from '../lib/read.js';\n---\n<p>{read()}</p>";
    const unknown = try refuse(&.{
        source("lib/read.js", "export const read = () => Publr.build.nothing();"),
        source("content/index.publr", page),
    }, .{});
    defer testing.allocator.free(unknown);
    try testing.expect(contains(unknown, "lib/read.js"));
    try testing.expect(contains(unknown, "Publr.build.nothing is not something"));

    const untyped = try refuse(&.{
        source("lib/read.js", "export const read = () => Publr.build.getEntry();"),
        source("content/index.publr", page),
    }, .{});
    defer testing.allocator.free(untyped);
    try testing.expect(contains(untyped, "name the type"));
}

test "helper modules preserve live bindings and track transitive imports" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const program = try load_test(&.{
        source(
            "lib/counter.ts",
            "export let count: number = 0; export function increment() { count++; }",
        ),
        source("lib/helpers.js", "export { count, increment } from './counter.ts';"),
        source("content/index.publr",
            \\---
            \\import {count, increment} from '../lib/helpers.js';
            \\increment();
            \\---
            \\<p>{count}</p>
        ),
    }, .{});
    defer destroy(program);
    var templates: std.ArrayList([]const u8) = .empty;
    const ctx: TestContext = .{
        .arena = arena,
        .templates = &templates,
    };
    const index = program.find("content/index.publr").?;
    const html = try render_test(arena, program, index, &ctx);
    try testing.expect(contains(html, "<p>1</p>"));
    try testing.expectEqual(@as(usize, 3), templates.items.len);
    try testing.expectEqualStrings(html, try render_test(arena, program, index, &ctx));
}

test "JavaScript expression boundaries include regex, comments and nested templates" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const markup = "<p>{Math.round(1.25)}|{/}/.test('}') ? 'yes' : 'no'}|" ++
        "{`outer ${`inner ${2}`}`}|{1 /* } */ + 2}{/* } */}</p>";
    const program = try load_test(&.{source("content/index.publr", markup)}, .{});
    defer destroy(program);
    const html = try render_test(arena, program, program.routes[0].template, &.{
        .arena = arena,
    });
    try testing.expectEqualStrings("<p>1|yes|outer inner 2|3</p>", html);
}

test "JavaScript: a record passed as a prop reaches the component" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const program = try load_test(&.{
        source("content/index.publr",
            \\---
            \\import Card from '../components/card.publr';
            \\const posts = Publr.build.getCollection({ type: 'post' });
            \\const cards = posts.map(item => <Card item={item} note="!" />);
            \\---
            \\<ul>{cards}</ul>
        ),
        card_component,
    }, .{});
    defer destroy(program);
    const html = try render_test(arena, program, program.routes[0].template, &.{
        .arena = arena,
    });
    try testing.expect(contains(html, "Second &lt;post&gt;!"));
}

test "JavaScript: a record passed to a computed component is the same record there" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const program = try load_test(&.{
        source("content/index.publr",
            \\---
            \\import Card from '../components/card.publr';
            \\const posts = Publr.build.getCollection({ type: 'post' });
            \\const cards = posts.map(item => <Card item={item} note="!" />);
            \\---
            \\<ul>{cards}</ul>
        ),
        source("components/card.publr", fenced(
            "const item = props.item; const title = item.title.toUpperCase();",
            "<li>{title}</li>",
        )),
    }, .{});
    defer destroy(program);
    const html = try render_test(arena, program, program.routes[0].template, &.{
        .arena = arena,
    });
    try testing.expect(contains(html, "SECOND &lt;POST&gt;"));
}

test "JavaScript cannot treat an ordinary object as raw markup" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const program = try load_test(&.{source("content/index.publr",
        \\---
        \\const untrusted = JSON.parse('{"kind":"text","value":"<script>bad()</script>"}');
        \\---
        \\<p>{untrusted}</p>
    )}, .{});
    defer destroy(program);
    try testing.expectError(
        error.InvalidJavaScriptChild,
        render_test(arena, program, program.routes[0].template, &.{
            .arena = arena,
        }),
    );
}

test "JavaScript supports nested conditional declarations in frontmatter" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const program = try load_test(&.{source("content/index.dynamic.publr",
        \\---
        \\const who = Publr.request.session;
        \\if (who) {
        \\  if (who.email) {
        \\    const stamp = Date.now();
        \\  }
        \\}
        \\---
        \\<p>{who ? who.email : 'guest'}</p>
    )}, .{});
    defer destroy(program);
    const index = program.routes[0].template;
    const ctx: TestContext = .{
        .arena = arena,
        .live = true,
        .email = "ada@example.com",
    };
    try testing.expect(program.templates[index].javascript != null);
    try testing.expectEqualStrings(
        "<p>ada@example.com</p>",
        try render_test(arena, program, index, &ctx),
    );
}

test "Publr.request.visitor: the visitor's id per request, empty for one nobody knows" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const program = try load_test(&.{
        source("content/plain.dynamic.publr",
            \\---
            \\const id = Publr.request.visitor;
            \\---
            \\<p>{id}</p>
        ),
        source("content/scripted.dynamic.publr",
            \\---
            \\const id = Publr.request.visitor;
            \\const shown = id ? id.slice(0, 4) : 'none';
            \\---
            \\<p>{shown}</p>
        ),
    }, .{});
    defer destroy(program);
    const ctx: TestContext = .{
        .arena = arena,
        .live = true,
        .visitor_id = "3f9c1e0a5b7d2c4e6f8a9b0c",
    };
    const nobody: TestContext = .{
        .arena = arena,
        .live = true,
    };

    for (program.routes) |route| {
        const rel = program.templates[route.template].rel;
        const scripted = std.mem.indexOf(u8, rel, "scripted") != null;
        const drawn = try render_test(arena, program, route.template, &ctx);
        const unknown = try render_test(arena, program, route.template, &nobody);

        const full = "<p>3f9c1e0a5b7d2c4e6f8a9b0c</p>";

        try testing.expectEqualStrings(if (scripted) "<p>3f9c</p>" else full, drawn);
        try testing.expectEqualStrings(if (scripted) "<p>none</p>" else "<p></p>", unknown);
    }

    const refused = try refuse(&.{source("content/index.publr",
        \\---
        \\const id = Publr.build.visitor;
        \\---
        \\<p>{id}</p>
    )}, .{});
    defer testing.allocator.free(refused);
    try testing.expect(contains(refused, "Publr.request.visitor"));
}

test "JavaScript refuses a Publr read templates do not have" {
    const refused = try refuse(&.{source("content/index.dynamic.publr",
        \\---
        \\const shown = [1].map((one) => one);
        \\const missing = Publr.request.nothing;
        \\---
        \\<p>{shown.length}{missing}</p>
    )}, .{});
    defer testing.allocator.free(refused);

    try testing.expect(contains(refused, "Publr.request.nothing"));
}

test "classes in strings: chosen by a value, kept in a helper, a helper at the root" {
    const program = try load_test(&.{
        source("lib/tones.js",
            \\export const dots = { request: 'bg-purple-600' };
        ),
        source("cases.js",
            \\export const extra = 'text-rose-500 -mr-1';
        ),
        source("content/index.publr",
            \\---
            \\import { dots } from '../lib/tones.js';
            \\import { extra } from '../cases.js';
            \\const lit = true;
            \\const dot = lit ? 'bg-lime-500' : dots.request;
            \\---
            \\<span class={`h-1.5 ${dot} ${extra}`}></span>
        ),
    }, .{});
    defer destroy(program);

    for ([_][]const u8{ "bg-purple-600", "text-rose-500", "-mr-1", "bg-lime-500" }) |class| {
        if (!has_class(program.classes, class)) {
            std.debug.print("missing class {s}\n", .{class});
            return error.TestUnexpectedResult;
        }
    }

    try testing.expect(!has_class(program.classes, "${dot}"));
}

test "classes handed to a component as plain attributes: classes, *_class and *_classes" {
    // The apostrophe opens a quoted string that never closes, so the search of quoted
    // strings stops there; the props are read as classes all the same.
    const program = try load_test(&.{
        source("components/line.publr",
            \\<li class={props.line_classes}><b class={props.title_class}>{props.text}</b></li>
        ),
        source("content/index.publr",
            \\---
            \\import Line from '../components/line.publr';
            \\---
            \\<p>Today's teas</p>
            \\<ul><Line text="Tea" line_classes="grid col-start-1" title_class="truncate" /></ul>
        ),
    }, .{});
    defer destroy(program);

    for ([_][]const u8{ "grid", "col-start-1", "truncate" }) |class| {
        if (!has_class(program.classes, class)) {
            std.debug.print("missing class {s}\n", .{class});
            return error.TestUnexpectedResult;
        }
    }
}

fn has_class(classes: []const []const u8, wanted: []const u8) bool {
    std.debug.assert(wanted.len > 0);
    std.debug.assert(classes.len <= std.math.maxInt(u32));

    for (classes) |class| {
        if (std.mem.eql(u8, class, wanted)) {
            return true;
        }
    }

    return false;
}

fn load_test(sources: []const Source, options: Options) !*Program {
    std.debug.assert(sources.len > 0);

    var diagnostic: Diagnostic = .{
        .arena = testing.allocator,
    };

    return load(testing.allocator, sources, &diagnostic, options) catch |err| {
        defer testing.allocator.free(diagnostic.message);
        std.debug.print("load failed: {s}\n", .{diagnostic.message});

        return err;
    };
}

/// Loads and expects the failure, returning its message (owned by the caller).
fn refuse(sources: []const Source, options: Options) ![]const u8 {
    std.debug.assert(sources.len > 0);

    var diagnostic: Diagnostic = .{
        .arena = testing.allocator,
    };

    if (load(testing.allocator, sources, &diagnostic, options)) |program| {
        destroy(program);

        return error.TestUnexpectedResult;
    } else |err| {
        try testing.expectEqual(error.Unsupported, err);

        return diagnostic.message;
    }
}

fn destroy(program: *Program) void {
    program.deinit();
    testing.allocator.destroy(program);
}

/// A stand-in for the site's context: two posts, a signed-in visitor when the test
/// says so, a fixed clock.
pub const TestContext = struct {
    arena: std.mem.Allocator,
    /// The path the project is served under, empty at the root.
    base: []const u8 = "",
    live: bool = false,
    email: ?[]const u8 = null,
    slug: ?[]const u8 = null,
    /// `Publr.request.visitor`: the id Publr keeps for this visitor.
    visitor_id: []const u8 = "",
    user_agent: ?[]const u8 = null,
    /// Where a page asked to be redirected, when the test wants to see it.
    redirected: ?*?[]const u8 = null,
    /// The signed-in user's custom fields, `<group>.<field>` and its text.
    user_fields: []const [2][]const u8 = &.{},
    /// The operations the render called, when the test wants to see them.
    calls: ?*std.ArrayList([]const u8) = null,
    /// Every template the render went through, when recording.
    templates: ?*std.ArrayList([]const u8) = null,
    /// `gone` stands as a reference the reader may not read, not as one left out.
    restricted_gone: bool = false,
    /// What plugins add before `</body>`, as the host writes it.
    end: []const u8 = "",
    /// `Publr.build.managed()`: someone else runs the site (Publr Cloud).
    is_managed: bool = false,
    /// `Publr.build.base()`: the app's mount path.
    mount_base: []const u8 = "",
    /// `Publr.build.baseUrl()`: the app's full address.
    address: []const u8 = "http://localhost:8080",
    /// `Publr.build.date`'s zone when the page names none.
    site_zone_rule: []const u8 = "UTC0",
    /// Where media addresses start, as a plugin gave it; empty for the site's own.
    media_origin: []const u8 = "",
    /// The language's address `base` ends with (`/en`), which no media address takes.
    language: []const u8 = "",
    /// What the engine said when a render threw, when the test wants to see it.
    thrown: ?*[]const u8 = null,

    pub const Entry = struct {
        id: []const u8,
        type: []const u8 = "post",
        slug: ?[]const u8,
        title: []const u8,
        created_at: []const u8,
        updated_at: []const u8,
        data: Data,
        restricted: bool = false,
        reason: []const u8 = "",
        message: []const u8 = "",
        parent: ?[]const u8 = null,
        state: []const u8 = "",
        failure: []const u8 = "",
    };
    pub const Data = struct {
        /// The record's title and slug fields, as a record's document holds them; none in a row.
        title: ?[]const u8 = null,
        slug: ?[]const u8 = null,
        content: []const u8,
        related: []const []const u8 = &.{},
        /// The `rows` repeater: one row per text, read as `row.data.content`.
        rows: []const []const u8 = &.{},

        pub fn javascript_value(data: Data, arena: std.mem.Allocator) !std.json.Value {
            std.debug.assert(data.rows.len <= 65536);

            // Built as the tree the host reads, no text between.
            var related: std.json.Array = .init(arena);
            var rows: std.json.Array = .init(arena);
            var price: std.json.ObjectMap = .empty;
            var document: std.json.ObjectMap = .empty;

            for (data.related) |id| {
                try related.append(.{
                    .string = id,
                });
            }

            for (data.rows) |text| {
                var row: std.json.ObjectMap = .empty;

                try row.put(arena, "content", .{
                    .string = text,
                });
                try rows.append(.{
                    .object = row,
                });
            }

            try price.put(arena, "GBP", .{
                .integer = 925,
            });

            if (data.title) |title| {
                try document.put(arena, "title", .{
                    .string = title,
                });
            }

            if (data.slug) |slug| {
                try document.put(arena, "slug", .{
                    .string = slug,
                });
            }

            try document.put(arena, "content", .{
                .string = data.content,
            });
            try document.put(arena, "excerpt", .{
                .string = "an excerpt",
            });
            try document.put(arena, "related", .{
                .array = related,
            });
            try document.put(arena, "rows", .{
                .array = rows,
            });
            try document.put(arena, "price", .{
                .object = price,
            });

            return .{
                .object = document,
            };
        }

        pub fn getCurrencies(data: Data, key: []const u8) []const []const u8 {
            std.debug.assert(key.len > 0);
            _ = data;

            return if (std.mem.eql(u8, key, "price")) &.{"GBP"} else &.{};
        }

        pub fn getAmount(data: Data, key: []const u8, currency: []const u8) ?i64 {
            std.debug.assert(key.len > 0);
            std.debug.assert(currency.len > 0);
            _ = data;

            const priced = std.mem.eql(u8, key, "price") and std.mem.eql(u8, currency, "GBP");

            return if (priced) 925 else null;
        }

        pub fn getText(data: Data, key: []const u8) ?[]const u8 {
            std.debug.assert(key.len > 0);

            if (std.mem.eql(u8, key, "content")) {
                return data.content;
            }

            if (std.mem.eql(u8, key, "excerpt")) {
                return "an excerpt";
            }

            return null;
        }

        pub fn getIds(data: Data, arena: std.mem.Allocator, key: []const u8) ![]const []const u8 {
            _ = arena;

            std.debug.assert(key.len > 0);

            return if (std.mem.eql(u8, key, "related")) data.related else &.{};
        }

        pub fn getItems(data: Data, arena: std.mem.Allocator, key: []const u8) ![]const Entry {
            std.debug.assert(key.len > 0);

            if (!std.mem.eql(u8, key, "rows")) {
                return &.{};
            }

            const items = try arena.alloc(Entry, data.rows.len);

            for (data.rows, 0..) |text, index| {
                items[index] = .{
                    .id = "",
                    .type = "",
                    .slug = null,
                    .title = "",
                    .created_at = "",
                    .updated_at = "",
                    .data = .{
                        .content = text,
                    },
                };
            }

            return items;
        }
    };
    pub const Session = struct {
        email: ?[]const u8 = null,
    };
    pub const QueryOptions = struct {
        limit: ?u32 = null,
        offset: ?u32 = null,
    };

    const posts = [_]Entry{
        .{
            .id = "p2",
            .slug = "second",
            .title = "Second <post>",
            .created_at = "2026-02-02T09:00:00.000Z",
            .updated_at = "2026-02-03T09:00:00.000Z",
            .data = .{
                .title = "Second <post>",
                .slug = "second",
                .content = "<p>Two</p>",
                .related = &.{ "p1", "gone", "p2" },
                .rows = &.{ "alpha", "beta" },
            },
        },
        .{
            .id = "p1",
            .slug = "first",
            .title = "First",
            .created_at = "2026-01-01T09:00:00.000Z",
            .updated_at = "2026-01-01T09:00:00.000Z",
            .data = .{
                .title = "First",
                .slug = "first",
                .content = "<p>One</p><script>alert(1)</script>",
            },
        },
    };

    pub fn report_javascript_error(ctx: *const TestContext, message: []const u8) void {
        std.debug.assert(message.len > 0);

        const kept = ctx.thrown orelse return;

        kept.* = ctx.arena.dupe(u8, message) catch "";
    }

    pub fn prerender(ctx: *const TestContext) TestContext {
        return .{
            .arena = ctx.arena,
            .slug = ctx.slug,
            .templates = ctx.templates,
        };
    }

    pub fn stale(ctx: *const TestContext) TestContext {
        return .{
            .arena = ctx.arena,
            .slug = ctx.slug,
        };
    }

    pub fn head_assets(ctx: *const TestContext, writer: *std.Io.Writer) !void {
        _ = ctx;

        try writer.writeAll("<style>/* css */</style>");
    }

    pub fn body_end(ctx: *const TestContext, writer: *std.Io.Writer) !void {
        try writer.writeAll(ctx.end);
    }

    pub fn media_base(ctx: *const TestContext) ![]const u8 {
        std.debug.assert(std.mem.endsWith(u8, ctx.base, ctx.language));
        std.debug.assert(ctx.base.len == 0 or ctx.base[0] == '/');

        if (ctx.media_origin.len > 0) {
            return ctx.media_origin;
        }

        return ctx.base[0 .. ctx.base.len - ctx.language.len];
    }

    pub fn url_base(ctx: *const TestContext) []const u8 {
        std.debug.assert(ctx.base.len == 0 or ctx.base[0] == '/');

        return ctx.base;
    }

    pub fn asset_url(ctx: *const TestContext, writer: *std.Io.Writer, path: []const u8) !void {
        _ = ctx;

        try writer.print("{s}?v=test", .{path});
    }

    pub fn param(ctx: *const TestContext, name: []const u8) ?[]const u8 {
        return if (std.mem.eql(u8, name, "slug")) ctx.slug else null;
    }

    pub fn entry(ctx: *const TestContext, type_id: []const u8, slug: []const u8) !Entry {
        _ = ctx;

        std.debug.assert(slug.len > 0);

        if (!std.mem.eql(u8, type_id, "post")) {
            return error.UnknownContentType;
        }

        for (posts) |post| {
            if (std.mem.eql(u8, post.slug.?, slug)) {
                return post;
            }
        }

        return error.EntryNotFound;
    }

    pub fn query(
        ctx: *const TestContext,
        type_id: []const u8,
        options: QueryOptions,
    ) ![]const Entry {
        _ = ctx;

        std.debug.assert(type_id.len > 0);

        if (!std.mem.eql(u8, type_id, "post")) {
            return error.UnknownContentType;
        }

        const end = @min(posts.len, options.limit orelse posts.len);

        return posts[0..end];
    }

    pub fn references(ctx: *const TestContext, ids: []const []const u8) ![]const Entry {
        var found: std.ArrayList(Entry) = .empty;

        std.debug.assert(ids.len <= 8);

        for (ids) |id| {
            if (ctx.restricted_gone and std.mem.eql(u8, id, "gone")) {
                var locked = posts[0];

                locked.id = "";
                locked.title = "";
                locked.type = "assessment";
                locked.restricted = true;
                locked.reason = "access";
                try found.append(ctx.arena, locked);
            }

            for (posts) |post| {
                if (std.mem.eql(u8, post.id, id)) {
                    try found.append(ctx.arena, post);
                }
            }
        }

        return found.items;
    }

    /// `site` is kept as the newest post is, its `related` field included; no other set is.
    pub fn settings(ctx: *const TestContext, name: []const u8) !?Entry {
        _ = ctx;

        std.debug.assert(name.len > 0);

        return if (std.mem.eql(u8, name, "site")) posts[0] else null;
    }

    pub fn first(ctx: *const TestContext, type_id: []const u8) !Entry {
        _ = ctx;

        std.debug.assert(type_id.len > 0);

        if (!std.mem.eql(u8, type_id, "post")) {
            return error.UnknownContentType;
        }

        return posts[0];
    }

    pub fn reference(ctx: *const TestContext, ids: []const []const u8) !Entry {
        const found = try ctx.references(ids);

        std.debug.assert(ids.len <= 8);

        if (found.len > 0) {
            return found[0];
        }

        return .{
            .id = "",
            .type = "",
            .slug = null,
            .title = "",
            .created_at = "",
            .updated_at = "",
            .data = .{
                .content = "",
            },
        };
    }

    pub fn money_code(
        ctx: *const TestContext,
        wanted: ?[]const u8,
        held: []const []const u8,
    ) !?[]const u8 {
        _ = ctx;
        std.debug.assert(held.len <= 1);

        if (held.len == 0) {
            return null;
        }

        return if (wanted == null or std.mem.eql(u8, wanted.?, "GBP")) "GBP" else null;
    }

    pub fn zone_rule(ctx: *const TestContext, named: []const u8) !?[]const u8 {
        std.debug.assert(ctx.site_zone_rule.len > 0);
        std.debug.assert(named.len <= 256);

        if (named.len > 0) {
            return @import("lib/zone.zig").rule_of(named);
        }

        return ctx.site_zone_rule;
    }

    pub fn money(ctx: *const TestContext, amount: i64, currency: []const u8) ![]const u8 {
        std.debug.assert(std.mem.eql(u8, currency, "GBP"));

        return std.fmt.allocPrint(ctx.arena, "£{d}", .{amount});
    }

    pub fn build_time(ctx: *const TestContext) i64 {
        _ = ctx;

        return 1000;
    }

    pub fn locale(ctx: *const TestContext) []const u8 {
        _ = ctx;

        return "en";
    }

    pub fn managed(ctx: *const TestContext) bool {
        return ctx.is_managed;
    }

    pub fn app_base(ctx: *const TestContext) []const u8 {
        return ctx.mount_base;
    }

    pub fn app_url(ctx: *const TestContext) []const u8 {
        return ctx.address;
    }

    pub fn languages(ctx: *const TestContext) !std.json.Value {
        std.debug.assert(ctx.address.len == 0 or ctx.address[0] != '/');

        return .{
            .array = .init(ctx.arena),
        };
    }

    pub fn now(ctx: *const TestContext) i64 {
        _ = ctx;

        return 2000;
    }

    pub fn session(ctx: *const TestContext) !Session {
        return .{
            .email = ctx.email,
        };
    }

    pub fn visitor(ctx: *const TestContext) []const u8 {
        return ctx.visitor_id;
    }

    pub fn header(ctx: *const TestContext, name: []const u8) ?[]const u8 {
        return if (std.mem.eql(u8, name, "user-agent")) ctx.user_agent else null;
    }

    pub fn cookie(ctx: *const TestContext, name: []const u8) ?[]const u8 {
        _ = ctx;

        return if (std.mem.eql(u8, name, "theme")) "dark" else null;
    }

    pub fn call(ctx: *const TestContext, operation: []const u8) !Entry {
        std.debug.assert(operation.len > 0);

        if (ctx.calls) |calls| {
            try calls.append(ctx.arena, operation);
        }

        return ctx.reference(&.{});
    }

    pub fn query_param(ctx: *const TestContext, name: []const u8) !?[]const u8 {
        _ = ctx;

        return if (std.mem.eql(u8, name, "error")) "NotEnoughStock" else null;
    }

    /// The posts' titles, newest first: what `*[_type == "post"]{ title }` answers here.
    pub fn run_query(
        ctx: *const TestContext,
        groq: []const u8,
        params: std.json.Value,
    ) !std.json.Value {
        std.debug.assert(groq.len > 0);
        std.debug.assert(params != .number_string);

        const Titled = struct {
            title: []const u8,
        };

        return tree_writer.of(ctx.arena, [_]Titled{
            .{
                .title = "Second <post>",
            },
            .{
                .title = "First",
            },
        });
    }

    /// One public file, `m1`: what a media field holding that id shows.
    pub fn media(ctx: *const TestContext, id: []const u8) !?std.json.Value {
        std.debug.assert(id.len > 0);

        if (!std.mem.eql(u8, id, "m1")) {
            return null;
        }

        return try tree_writer.of(ctx.arena, .{
            .url = "/media/2026/10/pancakes.png",
            .alt = "Pancakes",
        });
    }

    pub fn call_with(
        ctx: *const TestContext,
        operation: []const u8,
        input: std.json.Value,
    ) !Entry {
        std.debug.assert(operation.len > 0);
        std.debug.assert(input != .number_string);

        // A plugin's answer and its words for a failure, as hostile as they come: the page
        // prints them escaped.
        if (std.mem.eql(u8, operation, "test.hostile")) {
            var hostile = try ctx.call(operation);

            hostile.state = "failed";
            hostile.failure = "<script>alert(1)</script>\" onmouseover=\"x";

            return hostile;
        }

        return ctx.call(operation);
    }

    /// The posts whose `title` is the value asked for; every post when no field is named.
    pub fn find_records(
        ctx: *const TestContext,
        type_id: []const u8,
        field: []const u8,
        value: []const u8,
        limit: u32,
        offset: u32,
    ) ![]const Entry {
        std.debug.assert(type_id.len > 0);
        std.debug.assert(limit > 0 or offset == 0);

        const all = try ctx.query(type_id, .{});
        var kept: std.ArrayList(Entry) = .empty;

        for (all) |item| {
            if (field.len == 0 or std.mem.eql(u8, item.title, value)) {
                try kept.append(ctx.arena, item);
            }
        }

        return kept.items;
    }

    pub fn get_record(ctx: *const TestContext, type_id: []const u8, id: []const u8) !?Entry {
        std.debug.assert(type_id.len > 0);

        for (try ctx.query(type_id, .{})) |item| {
            if (std.mem.eql(u8, item.id, id)) {
                return item;
            }
        }

        return null;
    }

    pub fn user_field(ctx: *const TestContext, path: []const u8) !?[]const u8 {
        std.debug.assert(path.len > 0);

        for (ctx.user_fields) |pair| {
            if (std.mem.eql(u8, pair[0], path)) {
                return pair[1];
            }
        }

        return null;
    }

    pub fn redirect(ctx: *const TestContext, path: []const u8) !void {
        std.debug.assert(path.len > 0);

        const slot = ctx.redirected orelse return error.RedirectUnavailable;

        slot.* = path;
    }

    pub fn record_template(ctx: *const TestContext, rel: []const u8) void {
        std.debug.assert(rel.len > 0);

        const list = ctx.templates orelse return;

        list.append(ctx.arena, rel) catch |err| {
            std.debug.print("record_template: {s}\n", .{@errorName(err)});
        };
    }
};

const TestRenderer = Renderer(TestContext);

fn render_test(
    arena: std.mem.Allocator,
    program: *const Program,
    index: u32,
    ctx: *const TestContext,
) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const renderer: TestRenderer = .{
        .templates = program.templates,
        .pjsx = &.{},
        .arena = arena,
        .engine = program.engine,
    };

    try renderer.render(&out.writer, index, ctx, .{});

    return out.written();
}

fn contains(page: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, page, needle) != null;
}

fn source(rel: []const u8, text: []const u8) Source {
    return .{
        .rel = rel,
        .source = text,
    };
}

/// A frontmatter of one statement over a body: the shape most test templates take.
fn fenced(comptime statement: []const u8, comptime body: []const u8) []const u8 {
    return "---\n" ++ statement ++ "\n---\n" ++ body;
}

test "an app loads: queries, a loop, set:html, a layout with slot and props, routes; and renders" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("content/index.publr", fenced(
            "import Base from '../layouts/base.publr';",
            "<Base><h1>Hi &amp; bye</h1></Base>\n",
        )),
        source("content/posts/[slug].publr",
            \\---
            \\import Base from '../../layouts/base.publr';
            \\const post = Publr.build.getEntry();
            \\const body = post.content ?? '';
            \\---
            \\<Base title={post.title}>
            \\  <h1>{post.title}</h1>
            \\  <p data-id={post._id}>{post._updatedAt}</p>
            \\  <div class="body prose" set:html={body} />
            \\</Base>
        ),
        source("content/posts/index.publr",
            \\---
            \\import Base from '../../layouts/base.publr';
            \\const posts = Publr.build.getCollection({ limit: 100 });
            \\---
            \\<Base>
            \\  {posts.length === 0 ? (<p>None</p>) : null}
            \\  <ul>
            \\    {posts.map((post) => (
            \\      <li><a href={`/posts/${post.slug ?? ""}`}>{post.title}</a></li>
            \\    ))}
            \\  </ul>
            \\</Base>
        ),
        source("content/404.publr", "<p>lost</p>"),
        source("layouts/base.publr",
            \\---
            \\const ts = new Date().toISOString().slice(0, 19).replace('T', ' ');
            \\---
            \\<!DOCTYPE html>
            \\<html><head><title>{props.title ?? "Site"}</title></head>
            \\<body class="p-4"><main><slot /></main><footer>{ts}</footer></body></html>
        ),
    }, .{});
    defer destroy(program);

    // The route table: static before dynamic, the 404 apart.
    try testing.expectEqual(@as(usize, 3), program.routes.len);
    try testing.expectEqualStrings("/", program.routes[0].pattern);
    try testing.expectEqualStrings("/posts", program.routes[1].pattern);
    try testing.expectEqualStrings("/posts/:slug", program.routes[2].pattern);
    try testing.expectEqual(RouteKind.dynamic, program.routes[2].kind);
    try testing.expect(!program.routes[2].live);
    try testing.expectEqualStrings("content/404.publr", program.templates[program.error_404.?].rel);
    try testing.expectEqual(@as(usize, 0), program.islands.len);
    try testing.expectEqualStrings("body", program.classes[0]);
    try testing.expectEqualStrings("p-4", program.classes[1]);
    try testing.expectEqualStrings("prose", program.classes[2]);

    // A post page: the entry by slug, the title escaped, the body raw.
    const single_index = program.routes[2].template;
    const second_ctx: TestContext = .{
        .arena = arena,
        .slug = "second",
    };
    const single = try render_test(arena, program, single_index, &second_ctx);
    const head = "<!DOCTYPE html>\n<html><head><title>Second &lt;post&gt;</title>" ++
        "<style>/* css */</style></head>";
    try testing.expect(std.mem.startsWith(u8, single, head));

    // What plugins add to the end of every page goes where the layout closes the body.
    const ended_ctx: TestContext = .{
        .arena = arena,
        .slug = "second",
        .end = "<p>from a plugin</p>",
    };
    const ended = try render_test(arena, program, single_index, &ended_ctx);
    try testing.expect(std.mem.indexOf(u8, ended, "<p>from a plugin</p></body>") != null);
    try testing.expect(contains(single, "<h1>Second &lt;post&gt;</h1>"));
    try testing.expect(contains(single, "<p data-id=\"p2\">2026-02-03T09:00:00.000Z</p>"));
    try testing.expect(contains(single, "<div class=\"body prose\"><p>Two</p></div>"));
    try testing.expect(contains(single, "<footer>1970-01-01 00:00:01</footer>"));
    const nope_ctx: TestContext = .{
        .arena = arena,
        .slug = "nope",
    };
    const missing = render_test(arena, program, single_index, &nope_ctx);
    try testing.expectError(error.EntryNotFound, missing);

    // The listing: the loop, the template literal, the conditional's null arm.
    const listing_index = program.routes[1].template;
    const listing = try render_test(arena, program, listing_index, &.{
        .arena = arena,
    });
    try testing.expect(contains(listing, "<title>Site</title>"));
    try testing.expect(!contains(listing, "<p>None</p>"));
    const second_item = "<li><a href=\"/posts/second\">Second &lt;post&gt;</a></li>";
    try testing.expect(contains(listing, second_item));
    try testing.expect(contains(listing, "<li><a href=\"/posts/first\">First</a></li>"));

    const home = try render_test(arena, program, program.routes[0].template, &.{
        .arena = arena,
    });
    try testing.expect(contains(home, "<main><h1>Hi &amp; bye</h1></main>"));
}

const greeting_source = source("components/greeting.dynamic.publr",
    \\---
    \\const session = Publr.request.session;
    \\---
    \\{session ? (<b>Hi {session.email ?? ""}</b>) : (<a href="/admin">Sign in</a>)}
);
const latest_source = source("components/latest.publr",
    \\---
    \\const posts = Publr.build.getCollection({ type: 'post', limit: 3 });
    \\---
    \\<h2>{props.heading ?? "Latest"}</h2>
    \\<ul>{posts.map((p) => (<li>{p.title}</li>))}</ul>
    \\<slot />
);
const welcome_source = source("components/welcome.dynamic.publr",
    \\---
    \\const session = Publr.request.session;
    \\const latest = Publr.request.getCollection({ type: 'post', limit: 1 });
    \\---
    \\<p>For {session?.email ?? props.fallbackWho ?? "a guest"}:
    \\{latest.map((p) => (<b>{p.title}</b>))}</p>
);

test "references: getReferences follows a field, a component takes a record, its _type" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("components/card.publr",
            \\---
            \\const item = props.item;
            \\const more = Publr.build.getReferences(item, 'related');
            \\const first = Publr.build.getReference(item, 'related');
            \\const note = props.note ?? '?';
            \\---
            \\<li data-type={item._type}>{item.title}{note}
            \\ ({more.length}/{first._id})</li>
        ),
        source("content/posts/[slug].publr",
            \\---
            \\import Card from '../../components/card.publr';
            \\const post = Publr.build.getEntry();
            \\const related = Publr.build.getReferences(post, 'related');
            \\---
            \\<p>{post._type}</p>
            \\<ul>{related.map((item) => (<Card item={item} note="!" />))}</ul>
        ),
        source("content/index.publr",
            \\---
            \\const home = Publr.build.getEntry({ type: 'post', slug: 'first' });
            \\---
            \\<h1>{home.title}</h1>
        ),
        source("content/notes/[slug].publr",
            \\---
            \\const note = Publr.build.getEntry({ type: 'post' });
            \\---
            \\<h1>{note.title}</h1>
        ),
        source("components/latest.publr",
            \\---
            \\const newest = Publr.build.getEntry({ type: 'post' });
            \\---
            \\<b>{newest.title}</b>
        ),
    }, .{});
    defer destroy(program);

    // "gone" is left out; "p2" points back at the page's own entry, whose related list
    // is followed one level down by the card.
    const ctx: TestContext = .{
        .arena = arena,
        .slug = "second",
    };
    const single = program.find("content/posts/[slug].publr").?;
    const page = try render_test(arena, program, single, &ctx);
    try testing.expect(contains(page, "<p>post</p>"));
    try testing.expect(contains(page, "<li data-type=\"post\">First!\n (0/)</li>"));
    try testing.expect(contains(page, "<li data-type=\"post\">Second &lt;post&gt;!\n (2/p1)</li>"));
    try testing.expect(!contains(page, "gone"));

    // A record by type and slug from an index page; another type at a route's slug.
    const home = try render_test(arena, program, program.find("content/index.publr").?, &ctx);
    try testing.expect(contains(home, "<h1>First</h1>"));
    const note_index = program.find("content/notes/[slug].publr").?;
    const note = try render_test(arena, program, note_index, &ctx);
    try testing.expect(contains(note, "<h1>Second &lt;post&gt;</h1>"));

    // A component with no route reads the type's one record.
    const latest = try render_test(arena, program, program.find("components/latest.publr").?, &ctx);
    try testing.expectEqualStrings("<b>Second &lt;post&gt;</b>", latest);
}

test "references: a settings set follows its reference fields as a record does" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("content/index.publr",
            \\---
            \\const site = Publr.build.settings('site');
            \\const first = Publr.build.getReference(site, 'related');
            \\const all = Publr.build.getReferences(site, 'related');
            \\const hidden = Object.keys(site).includes('__publr_entry') ? 'shown' : 'kept';
            \\---
            \\<p>{hidden}:{first._id}:{all.length}</p>
        ),
    }, .{});
    defer destroy(program);

    const ctx: TestContext = .{
        .arena = arena,
    };
    const page = try render_test(arena, program, program.find("content/index.publr").?, &ctx);

    try testing.expectEqualStrings("<p>kept:p1:2</p>", page);
}

test "references: one the reader may not read stands in place, saying its type and why" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("content/posts/[slug].publr",
            \\---
            \\const post = Publr.build.getEntry();
            \\const related = Publr.build.getReferences(post, 'related');
            \\---
            \\<ul>{related.map((item) => (
            \\  <li>{item._restricted && item._reason}{item.title}</li>
            \\))}</ul>
        ),
        source("content/notes/[slug].publr",
            \\---
            \\const post = Publr.build.getEntry({ type: 'post' });
            \\const related = Publr.build.getReferences(post, 'related');
            \\const names = related.map((item) =>
            \\  item._restricted ? `(${item._reason})` : item.title);
            \\---
            \\<p>{names.join(', ')}</p>
        ),
    }, .{});
    defer destroy(program);

    const ctx: TestContext = .{
        .arena = arena,
        .slug = "second",
        .restricted_gone = true,
    };
    const posts_page = program.find("content/posts/[slug].publr").?;
    const typed = try render_test(arena, program, posts_page, &ctx);
    try testing.expect(contains(typed, "<li>First</li><li>access</li>"));
    const notes_page = program.find("content/notes/[slug].publr").?;
    const scripted = try render_test(arena, program, notes_page, &ctx);
    try testing.expect(contains(scripted, "First, (access), Second &lt;post&gt;"));
}

test "entries: a record has no parent; a term's is the id of the one above" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("content/posts/[slug].publr",
            \\---
            \\const post = Publr.build.getEntry();
            \\---
            \\<p>{post.parent ?? 'root'}</p>
        ),
        source("content/notes/[slug].publr",
            \\---
            \\const post = Publr.build.getEntry({ type: 'post' });
            \\const above = post.parent === undefined ? 'root' : post.parent;
            \\---
            \\<p>{above}</p>
        ),
    }, .{});
    defer destroy(program);

    const ctx: TestContext = .{
        .arena = arena,
        .slug = "second",
    };
    const posts_page = program.find("content/posts/[slug].publr").?;
    const typed = try render_test(arena, program, posts_page, &ctx);
    try testing.expect(contains(typed, "<p>root</p>"));
    const notes_page = program.find("content/notes/[slug].publr").?;
    const scripted = try render_test(arena, program, notes_page, &ctx);
    try testing.expect(contains(scripted, "<p>root</p>"));
}

test "repeaters: a repeater field is its rows, each the row's own fields" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("content/posts/[slug].publr",
            \\---
            \\const post = Publr.build.getEntry();
            \\const rows = post.rows;
            \\const none = post.missing ?? [];
            \\---
            \\<ol>{rows.map((row) => (<li>{row.content}</li>))}</ol>
            \\<i>{rows.length}/{none.length}</i>
        ),
    }, .{});
    defer destroy(program);

    const ctx: TestContext = .{
        .arena = arena,
        .slug = "second",
    };
    const page_index = program.find("content/posts/[slug].publr").?;
    const page = try render_test(arena, program, page_index, &ctx);
    try testing.expectEqualStrings("<ol><li>alpha</li><li>beta</li></ol>\n<i>2/0</i>", page);
}

test "money: a field written as the site writes it; anything else writes nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("content/posts/[slug].publr",
            \\---
            \\const post = Publr.build.getEntry();
            \\const price = Publr.build.money(post.price);
            \\const euros = Publr.build.money(post.price, 'EUR');
            \\---
            \\<title>{price}</title><b>{price}</b><i>{euros}</i>
            \\<s aria-label={price}>{`${price}`}</s>
            \\<code>{JSON.stringify({ price })}</code>
        ),
        source("content/index.publr",
            \\---
            \\const posts = Publr.build.getCollection({ type: 'post' });
            \\---
            \\<ul>{posts.map(post => <li>{Publr.build.money(post.price)}</li>)}</ul>
        ),
    }, .{});
    defer destroy(program);

    const ctx: TestContext = .{
        .arena = arena,
        .slug = "second",
    };
    const page_index = program.find("content/posts/[slug].publr").?;
    const page = try render_test(arena, program, page_index, &ctx);
    try testing.expectEqualStrings(
        "<title>£925</title><b><data value=\"9.25\" data-currency=\"GBP\">£925</data></b>" ++
            "<i></i>\n<s aria-label=\"£925\">£925</s>\n" ++
            "<code>{&quot;price&quot;:&quot;£925&quot;}</code>",
        page,
    );

    const index = program.find("content/index.publr").?;
    const listing = try render_test(arena, program, index, &ctx);
    try testing.expect(contains(
        listing,
        "<li><data value=\"9.25\" data-currency=\"GBP\">£925</data></li>",
    ));

    const cheap = try load_test(&.{
        source("content/index.publr",
            \\---
            \\const price = Publr.build.money('cheap');
            \\---
            \\<b>{price}</b>
        ),
    }, .{});
    defer destroy(cheap);
    const nothing = try render_test(arena, cheap, cheap.find("content/index.publr").?, &ctx);
    try testing.expectEqualStrings("<b></b>", nothing);
}

test "date: a moment on the site's clock, or on the zone the page names" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1796907909000 is 2026-12-10 13:05:09 UTC.
    const program = try load_test(&.{
        source("content/index.publr",
            \\---
            \\const at = 1796907909000;
            \\const site = Publr.build.date(at);
            \\const tokyo = Publr.build.date(new Date(at), {
            \\  zone: 'Asia/Tokyo',
            \\  format: 'ddd D MMM HH:mm Z',
            \\});
            \\const iso = Publr.build.date('2026-07-01T10:00:00Z', { format: 'HH:mm' });
            \\---
            \\<b>{site}</b><i>{tokyo}</i><u>{iso}</u>
        ),
        source("content/wrong.publr",
            \\---
            \\const text = Publr.build.date(0, { zone: 'Mars/Olympus' });
            \\---
            \\<b>{text}</b>
        ),
    }, .{});
    defer destroy(program);

    const ctx: TestContext = .{
        .arena = arena,
        .site_zone_rule = "CET-1CEST,M3.5.0,M10.5.0/3",
    };
    const page = try render_test(arena, program, program.find("content/index.publr").?, &ctx);
    try testing.expectEqualStrings(
        "<b>2026-12-10 14:05</b><i>Thu 10 Dec 22:05 +09:00</i><u>12:00</u>",
        page,
    );

    const refused = render_test(arena, program, program.find("content/wrong.publr").?, &ctx);

    try testing.expectError(error.UnknownTimeZone, refused);
}

test "base: a script's source goes under the base the project is served at, its body not" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("content/index.publr",
            \\<script src="/shop.js" defer></script><script>const home = "/";</script>
            \\<script src="https://cdn.example/a.js"></script><a href="/cart">Bag</a>
        ),
    }, .{});
    defer destroy(program);

    const ctx: TestContext = .{
        .arena = arena,
        .base = "/demo/shop",
    };
    const page = try render_test(arena, program, program.find("content/index.publr").?, &ctx);

    try testing.expect(contains(page, "<script src=\"/demo/shop/shop.js\" defer></script>"));
    try testing.expect(contains(page, "<script>const home = \"/\";</script>"));
    try testing.expect(contains(page, "<script src=\"https://cdn.example/a.js\"></script>"));
    try testing.expect(contains(page, "href=\"/demo/shop/cart\""));
}

test "base: media addresses start where the site's media is served, the rest under the base" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("content/index.publr",
            \\---
            \\const body = '<p><img src="/media/a.png" alt="A"></p>';
            \\const photo = '/media/b.png?w=400';
            \\---
            \\<img src="/media/c.png"><img src={photo}><a href="/cart">Bag</a>
            \\<img srcset="/media/d.png 1x, /media/d.png?w=800 2x">
            \\<div set:html={body} />
        ),
    }, .{});
    defer destroy(program);

    const index = program.find("content/index.publr").?;
    const own: TestContext = .{
        .arena = arena,
        .base = "/demo/shop",
    };
    const page = try render_test(arena, program, index, &own);

    try testing.expect(contains(page, "<img src=\"/demo/shop/media/c.png\">"));
    try testing.expect(contains(page, "<img src=\"/demo/shop/media/b.png?w=400\">"));
    try testing.expect(contains(page, "<img src=\"/demo/shop/media/a.png\" alt=\"A\">"));

    // A page in a second language: its links are under the language's address, the library's
    // files at the one address they have.
    const english: TestContext = .{
        .arena = arena,
        .base = "/demo/shop/en",
        .language = "/en",
    };
    const translated = try render_test(arena, program, index, &english);

    try testing.expect(contains(translated, "<img src=\"/demo/shop/media/c.png\">"));
    try testing.expect(contains(translated, "<img src=\"/demo/shop/media/b.png?w=400\">"));
    try testing.expect(contains(translated, "<img src=\"/demo/shop/media/a.png\" alt=\"A\">"));
    try testing.expect(contains(translated, "srcset=\"/demo/shop/media/d.png 1x, " ++
        "/demo/shop/media/d.png?w=800 2x\""));
    try testing.expect(contains(translated, "href=\"/demo/shop/en/cart\""));

    const elsewhere: TestContext = .{
        .arena = arena,
        .base = "/demo/shop",
        .media_origin = "https://cdn.test",
    };
    const served = try render_test(arena, program, index, &elsewhere);

    try testing.expect(contains(served, "<img src=\"https://cdn.test/media/c.png\">"));
    try testing.expect(contains(served, "<img src=\"https://cdn.test/media/b.png?w=400\">"));
    try testing.expect(contains(served, "<img src=\"https://cdn.test/media/a.png\" alt=\"A\">"));
    try testing.expect(contains(served, "href=\"/demo/shop/cart\""));
}

test "set:html: what a page prints as markup is sanitized, a field or a computed value" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("content/posts/[slug].publr",
            \\---
            \\const post = Publr.build.getEntry();
            \\---
            \\<div set:html={post.content} />
        ),
        source("content/scripted.publr",
            \\---
            \\const parts = ['<b>kept</b>', '<script>alert(1)</script>', '<img src=x onerror=y>'];
            \\const body = parts.join('');
            \\---
            \\<div set:html={body} />
        ),
    }, .{});
    defer destroy(program);

    const ctx: TestContext = .{
        .arena = arena,
        .slug = "first",
    };
    const field_index = program.find("content/posts/[slug].publr").?;
    const field = try render_test(arena, program, field_index, &ctx);
    try testing.expect(contains(field, "<div><p>One</p></div>"));
    try testing.expect(!contains(field, "script"));

    const scripted_index = program.find("content/scripted.publr").?;
    const scripted = try render_test(arena, program, scripted_index, &ctx);
    try testing.expect(contains(scripted, "<div><b>kept</b><img src=\"x\"></div>"));
    try testing.expect(!contains(scripted, "onerror"));
}

test "set:json: a script's data as JSON that cannot close it, a field or a computed value" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("content/posts/[slug].publr",
            \\---
            \\const post = Publr.build.getEntry();
            \\---
            \\<script type="application/ld+json" set:json={post.content} />
        ),
        source("content/scripted.publr",
            \\---
            \\const data = { '@type': 'Product', name: 'Sink </script><b>', price: 12 };
            \\---
            \\<script type="application/ld+json" set:json={data}></script>
            \\<script type="application/ld+json" set:json={{ "@type": "Thing", price: 12 }} />
            \\<p>after</p>
        ),
    }, .{});
    defer destroy(program);

    const ctx: TestContext = .{
        .arena = arena,
        .slug = "first",
    };
    const field_index = program.find("content/posts/[slug].publr").?;
    const field = try render_test(arena, program, field_index, &ctx);
    try testing.expect(contains(
        field,
        "<script type=\"application/ld+json\">\"\\u003cp\\u003eOne\\u003c/p\\u003e",
    ));
    try testing.expect(!contains(field, "<script>alert"));

    const scripted_index = program.find("content/scripted.publr").?;
    const scripted = try render_test(arena, program, scripted_index, &ctx);
    try testing.expect(contains(scripted, "<script type=\"application/ld+json\">{\"@type\":" ++
        "\"Product\",\"name\":\"Sink \\u003c/script\\u003e\\u003cb\\u003e\",\"price\":12}" ++
        "</script>"));
    try testing.expect(contains(scripted, "{\"@type\":\"Thing\",\"price\":12}</script>"));
    try testing.expect(contains(scripted, "<p>after</p>"));

    const with_content = try refuse(&.{
        source("content/index.publr", "<script set:json={1}>x</script>"),
    }, .{});
    defer testing.allocator.free(with_content);

    try testing.expect(contains(with_content, "takes no content"));
}

test "set:json inside an expression: a script a condition or a list writes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("content/index.publr",
            \\---
            \\const data = { name: 'Sink </script><b>', price: 12 };
            \\const none = null;
            \\---
            \\{data ? <script type="application/ld+json" set:json={data}/> : null}
            \\{none ? <script type="application/ld+json" set:json={none}/> : null}
            \\{[1, 2].map((n) => <script type="application/ld+json" set:json={{ n }}></script>)}
        ),
    }, .{});
    defer destroy(program);

    const ctx: TestContext = .{
        .arena = arena,
    };
    const html = try render_test(arena, program, program.find("content/index.publr").?, &ctx);

    try testing.expect(contains(html, "<script type=\"application/ld+json\">{\"name\":" ++
        "\"Sink \\u003c/script\\u003e\\u003cb\\u003e\",\"price\":12}</script>"));
    try testing.expect(contains(html, "{\"n\":1}</script>"));
    try testing.expect(contains(html, "{\"n\":2}</script>"));
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, html, "<script"));

    const with_content = try refuse(&.{
        source("content/index.publr", "{true ? <script set:json={1}>x</script> : null}"),
    }, .{});
    defer testing.allocator.free(with_content);

    try testing.expect(contains(with_content, "takes no content"));
}

test "void elements inside an expression end at their `>`, as in the markup around it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("content/index.publr",
            \\---
            \\const icon = '/a.svg';
            \\const tags = <><meta name="a" content="b"><link rel="canonical" href="/x"></>;
            \\---
            \\{icon ? <link rel="icon" href={icon}> : <meta name="none">}
            \\{tags}
            \\{[1].map(() => <p>one<br>two<img src="/a.png" alt=""><input disabled><hr></p>)}
            \\{true && <picture><source srcset="/a.avif"><img src="/a.jpg" alt=""/></picture>}
        ),
        source("content/feed.xml.publr",
            \\---
            \\const urls = ['https://a.test/1'];
            \\---
            \\<rss>{urls.map((url) => <item><link>{url}</link></item>)}</rss>
        ),
    }, .{});
    defer destroy(program);

    const ctx: TestContext = .{
        .arena = arena,
    };
    const html = try render_test(arena, program, program.find("content/index.publr").?, &ctx);

    try testing.expect(contains(html, "<link rel=\"icon\" href=\"/a.svg\">"));
    try testing.expect(contains(html, "<meta name=\"a\" content=\"b\"><link rel=\"canonical\""));
    try testing.expect(contains(html, "<p>one<br>two<img src=\"/a.png\" alt=\"\"><input " ++
        "disabled><hr></p>"));
    try testing.expect(contains(html, "<source srcset=\"/a.avif\"><img src=\"/a.jpg\""));
    try testing.expect(!contains(html, "</link>"));

    const feed_index = program.find("content/feed.xml.publr").?;
    const feed = try render_test(arena, program, feed_index, &ctx);

    try testing.expect(contains(feed, "<item><link>https://a.test/1</link></item>"));
}

test "set:markdown: Markdown printed as HTML, sanitized, a field or a computed value" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("content/posts/[slug].publr",
            \\---
            \\const post = Publr.build.getEntry();
            \\---
            \\<div set:markdown={post.content} />
        ),
        source("content/scripted.publr",
            \\---
            \\const lines = ['# Hi', '', '*there* [x](/docs) <script>alert(1)</script>'];
            \\const body = lines.join('\n');
            \\---
            \\<article set:markdown={body} />
        ),
    }, .{});
    defer destroy(program);

    const ctx: TestContext = .{
        .arena = arena,
        .slug = "first",
    };
    const field_index = program.find("content/posts/[slug].publr").?;
    const field = try render_test(arena, program, field_index, &ctx);
    try testing.expect(contains(field, "<div><p>One</p>"));
    try testing.expect(!contains(field, "script"));

    const scripted_index = program.find("content/scripted.publr").?;
    const scripted = try render_test(arena, program, scripted_index, &ctx);
    try testing.expect(contains(scripted, "<h1>Hi</h1>"));
    try testing.expect(contains(scripted, "<em>there</em> <a href=\"/docs\">x</a>"));
    try testing.expect(!contains(scripted, "alert"));

    const twice = try refuse(&.{
        source("content/index.publr", "<div set:html={'a'} set:markdown={'b'} />"),
    }, .{});
    defer testing.allocator.free(twice);
    try testing.expect(contains(twice, "sets its content twice"));
}

test "a Markdown page: routed by its name, drawn in its layout, braces as text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("layouts/base.publr",
            \\<html><head><title>{props.title ?? "Site"}</title></head>
            \\<body><main><slot /></main><p>{props.summary ?? ""}</p></body></html>
        ),
        source("content/guide/install.md",
            \\---
            \\layout: ../../layouts/base.publr
            \\title: Q&A "quoted"
            \\summary: '{not} an expression'
            \\---
            \\# Install {now}
            \\
            \\See [the docs](/docs) and `{code}`.
            \\
        ),
        source("content/404.md", "# Not here"),
        source("content/index.publr", "<p>home</p>"),
    }, .{});
    defer destroy(program);

    const ctx: TestContext = .{
        .arena = arena,
    };
    const matched = program.match("/guide/install").?;
    const page = try render_test(arena, program, matched.route.template, &ctx);

    try testing.expect(contains(page, "<title>Q&amp;A &quot;quoted&quot;</title>"));
    try testing.expect(contains(page, "<h1>Install &#123;now&#125;</h1>"));
    try testing.expect(contains(page, "<a href=\"/docs\">the docs</a>"));
    try testing.expect(contains(page, "<code>&#123;code&#125;</code>"));
    try testing.expect(contains(page, "<p>{not} an expression</p>"));
    try testing.expectEqualStrings("content/404.md", program.templates[program.error_404.?].rel);
    try testing.expect(!is_source("README.md"));
    try testing.expect(!is_source("components/notes.md"));

    const refused = try refuse(&.{
        source("content/[slug].md", "# x"),
    }, .{});
    defer testing.allocator.free(refused);
    try testing.expect(contains(refused, "content/[slug].md: a Markdown page has no record"));
}

test "queries: a GROQ answer is plain JSON; param reads the address's query string" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("content/index.publr",
            \\---
            \\const posts = Publr.build.query('*[_type == $type]{ title }', { type: 'post' });
            \\---
            \\<ul>{posts.map(post => <li>{post.title}</li>)}</ul>
        ),
        source("content/live.dynamic.publr",
            \\---
            \\const refused = Publr.request.param('error');
            \\---
            \\<p>{refused}</p>
        ),
    }, .{});
    defer destroy(program);

    const ctx: TestContext = .{
        .arena = arena,
        .live = true,
    };
    const listed_page = program.find("content/index.publr").?;
    const listing = try render_test(arena, program, listed_page, &ctx);

    try testing.expect(contains(listing, "<li>Second &lt;post&gt;</li><li>First</li>"));

    const live_page = program.find("content/live.dynamic.publr").?;
    const live = try render_test(arena, program, live_page, &ctx);

    try testing.expect(contains(live, "<p>NotEnoughStock</p>"));
}

test "a call's state and error print escaped, in text and in attributes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("content/live.dynamic.publr",
            \\---
            \\const quote = Publr.request.call('test.hostile', { item: 'tea' });
            \\---
            \\<p data-state={quote.state} title={quote.error}>{quote.error}</p>
        ),
    }, .{});
    defer destroy(program);

    const ctx: TestContext = .{
        .arena = arena,
        .live = true,
    };
    const live_page = program.find("content/live.dynamic.publr").?;
    const page = try render_test(arena, program, live_page, &ctx);
    const words = "&lt;script&gt;alert(1)&lt;/script&gt;&quot; onmouseover=&quot;x";

    try testing.expect(contains(page, "data-state=\"failed\""));
    try testing.expect(contains(page, "title=\"" ++ words ++ "\">" ++ words ++ "</p>"));
    try testing.expect(!contains(page, "<script>"));
}

test "reads: get, findOne and find by one field run as script; more than one field is refused" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("content/index.publr",
            \\---
            \\const first = Publr.build.get('post', 'p1');
            \\const none = Publr.build.get('post', 'nope');
            \\const named = Publr.build.findOne('post', 'title', 'First');
            \\const all = Publr.build.find('post');
            \\const some = Publr.build.find('post', { title: 'First' });
            \\---
            \\<p>{first.title}|{none === null ? "none" : "?"}|{named._id}|{all.length}|
            \\{some.length}</p>
        ),
        source("content/two.publr",
            \\---
            \\const both = Publr.build.find('post', { title: 'First', slug: 'first' });
            \\---
            \\<p>{both.length}</p>
        ),
    }, .{});
    defer destroy(program);

    const ctx: TestContext = .{
        .arena = arena,
    };
    const index = program.find("content/index.publr").?;
    try testing.expect(program.templates[index].javascript != null);
    const page = try render_test(arena, program, index, &ctx);
    try testing.expectEqualStrings("<p>First|none|p1|2|\n1</p>", page);

    const two = program.find("content/two.publr").?;
    try testing.expectError(error.FindTakesOneField, render_test(arena, program, two, &ctx));
}

test "islands: dynamic is inferred from Publr.request, `island` defers, dynamic needs dynamic" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        greeting_source,
        latest_source,
        welcome_source,
        source("content/index.publr",
            \\---
            \\import Greeting from '../components/greeting.dynamic.publr';
            \\import Latest from '../components/latest.publr';
            \\---
            \\<head></head>
            \\<Greeting dynamic eager><span>…</span></Greeting>
            \\<Latest heading="New" island eager cache="0">more</Latest>
            \\<Latest island prerender={false} eager />
            \\<Latest />
        ),
        source("content/whoami.dynamic.publr",
            \\---
            \\import Greeting from '../components/greeting.dynamic.publr';
            \\const ua = Publr.request.header('user-agent');
            \\---
            \\<head></head><Greeting dynamic /><p>{ua ?? "?"}</p>
        ),
        source("content/posts/index.dynamic.publr",
            \\---
            \\import Greeting from '../../components/greeting.dynamic.publr';
            \\const posts = Publr.build.getCollection({ limit: 5 });
            \\---
            \\<head></head><Greeting dynamic />{posts.map((p) => (<li>{p.title}</li>))}
        ),
        source("content/guest.publr",
            \\---
            \\import Welcome from '../components/welcome.dynamic.publr';
            \\---
            \\<head></head><Welcome dynamic eager fallbackWho="the best person ever" />
        ),
        source("content/stale.publr", fenced(
            "import Latest from '../components/latest.publr';",
            "<head></head><Latest island eager />",
        )),
    }, .{});
    defer destroy(program);

    const greeting = program.templates[program.find(greeting_source.rel).?];
    try testing.expect(greeting.dynamic);
    const latest = program.templates[program.find(latest_source.rel).?];
    try testing.expect(!latest.dynamic);

    // Four islands: greeting, latest with a heading, latest bare, welcome.
    try testing.expectEqual(@as(usize, 4), program.islands.len);
    const greeting_island = program.find_island("greeting").?;
    try testing.expect(greeting_island.dynamic);
    try testing.expectEqual(@as(u32, 0), greeting_island.max_age);
    const bare = program.find_island("latest").?;
    try testing.expect(!bare.dynamic);
    // Opt-out caching: a minute unless told otherwise.
    try testing.expectEqual(@as(u32, 60), bare.max_age);
    const keyed = try compile.island_key(arena, latest_source.rel, &.{"heading=New"});
    const with_heading = program.find_island(keyed).?;
    try testing.expectEqual(@as(u32, 0), with_heading.max_age);
    try testing.expectEqualStrings("heading", with_heading.props[0].name);
    try testing.expectEqualStrings("New", with_heading.props[0].value.?);

    // The home page: a dynamic island's placeholder with the fallback, a static
    // island's placeholder, an embedded render, and the page facts.
    const home_index = program.find("content/index.publr").?;
    const home_template = program.templates[home_index];
    try testing.expect(!home_template.dynamic);
    try testing.expect(home_template.page_islands());
    try testing.expectEqual(@as(usize, 2), home_template.static_island_keys.len);
    try testing.expectEqualStrings("greeting", home_template.dynamic_eager_keys[0]);
    const home = try render_test(arena, program, home_index, &.{
        .arena = arena,
    });
    const placeholder = "<publr-island src=\"/_islands/greeting\" credentials>" ++
        "<span>…</span></publr-island>";
    try testing.expect(contains(home, placeholder));
    try testing.expect(contains(home, "\">more</publr-island>"));
    try testing.expect(contains(home, "<publr-island src=\"/_islands/latest\"></publr-island>"));
    const embedded = "<h2>Latest</h2>\n<ul><li>Second &lt;post&gt;</li><li>First</li></ul>";
    try testing.expect(contains(home, embedded));
    const styles = std.mem.count(u8, home, "<style>/* css */</style></head>");
    try testing.expectEqual(@as(usize, 1), styles);
    // Rendered live, the dynamic island is flattened into the page.
    const live_ctx: TestContext = .{
        .arena = arena,
        .live = true,
        .email = "a@example.com",
    };
    const home_live = try render_test(arena, program, home_index, &live_ctx);
    try testing.expect(!contains(home_live, "/_islands/greeting"));
    try testing.expect(contains(home_live, "<b>Hi a@example.com</b>"));

    // A live page flattens its dynamic islands: no placeholders.
    const whoami_index = program.find("content/whoami.dynamic.publr").?;
    try testing.expect(program.templates[whoami_index].dynamic);
    try testing.expect(!program.templates[whoami_index].page_islands());
    const browser_ctx: TestContext = .{
        .arena = arena,
        .live = true,
        .user_agent = "TestBrowser",
    };
    const whoami = try render_test(arena, program, whoami_index, &browser_ctx);
    try testing.expect(contains(whoami, "<a href=\"/admin\">Sign in</a><p>TestBrowser</p>"));

    // `.dynamic.publr`: dynamic although it reads only Publr.build; its route is the
    // plain `/posts`, and it is live.
    for (program.routes) |route| {
        if (std.mem.eql(u8, route.pattern, "/posts")) {
            try testing.expect(route.live);
            const rel = program.templates[route.template].rel;
            try testing.expectEqualStrings("content/posts/index.dynamic.publr", rel);
        }
    }

    // `prerender`: the build-time render is the placeholder, the same props in hand;
    // the component decides the precedence.
    const guest_index = program.find("content/guest.publr").?;
    const guest = try render_test(arena, program, guest_index, &.{
        .arena = arena,
    });
    const prerendered = "credentials prerendered><p>For the best person ever:\n" ++
        "<b>Second &lt;post&gt;</b></p></publr-island>";
    try testing.expect(contains(guest, prerendered));
    const who = "fallbackWho=the best person ever";
    const welcome_key = try compile.island_key(arena, welcome_source.rel, &.{who});
    const guest_keys = program.templates[guest_index].dynamic_idle_keys;
    try testing.expectEqualStrings(guest_keys[0], welcome_key);
    const me_ctx: TestContext = .{
        .arena = arena,
        .live = true,
        .email = "me@example.com",
    };
    const guest_live = try render_test(arena, program, guest_index, &me_ctx);
    try testing.expect(contains(guest_live, "<p>For me@example.com:\n"));

    // `prerender` on a static island: the build's own copy of the fragment through
    // `stale()`, which records nothing, and nothing on screen waits.
    const stale_index = program.find("content/stale.publr").?;
    var recorded: std.ArrayList([]const u8) = .empty;
    const stale_ctx: TestContext = .{
        .arena = arena,
        .templates = &recorded,
    };
    const stale = try render_test(arena, program, stale_index, &stale_ctx);
    const stale_copy = "<publr-island src=\"/_islands/latest\" prerendered><h2>Latest</h2>";
    try testing.expect(contains(stale, stale_copy));
    try testing.expectEqualStrings("latest", program.templates[stale_index].static_idle_keys[0]);
    // The page itself, not the island's template.
    try testing.expectEqual(@as(usize, 1), recorded.items.len);
    try testing.expectEqualStrings("content/stale.publr", recorded.items[0]);
}

const Refusal = struct {
    sources: []const Source,
    message: []const u8,
};

const index_page = source("content/index.publr", "");
const latest_component = source(
    "components/latest.publr",
    fenced("const posts = Publr.build.getCollection({ type: 'post' });", "{posts.length}"),
);
const greeting_component = source(
    "components/greeting.dynamic.publr",
    fenced("const who = Publr.request.session;", "{who?.email ?? \"\"}"),
);
const latest_import = "import Latest from '../components/latest.publr';";
const greeting_import = "import Greeting from '../components/greeting.dynamic.publr';";
const posts_query = "const posts = Publr.build.getCollection({ type: 'post' });";

const dynamic_placement = "content/oops.publr: components/greeting.dynamic.publr is dynamic, " ++
    "so it renders per request wherever it is placed. Say so here: <Greeting dynamic />";

const refusals = [_]Refusal{
    .{
        .sources = &.{source("content/index.publr", "<img src=\"/_app/logo.svg\" />")},
        .message = "content/index.publr: /_app/logo.svg: /_app/ holds only what Publr " ++
            "generates; a file in public/ is served at its own path under the app's mount",
    },
    .{
        .sources = &.{
            source("components/fresh.dynamic.publr", fenced(posts_query, "<b>{posts.length}</b>")),
            source("content/uses.publr", fenced(
                "import Fresh from '../components/fresh.dynamic.publr';",
                "<Fresh dynamic dynamic-if=\"signedIn\" />",
            )),
        },
        .message = "content/uses.publr: <Fresh dynamic dynamic-if> — use one: dynamic fetches " ++
            "it on every view, dynamic-if only when its condition holds",
    },
    .{
        .sources = &.{
            source("components/fresh.dynamic.publr", fenced(posts_query, "<b>{posts.length}</b>")),
            source("content/uses.publr", fenced(
                "import Fresh from '../components/fresh.dynamic.publr';",
                "<Fresh dynamic-if={signedIn} />",
            )),
        },
        .message = "content/uses.publr: <Fresh dynamic-if={…}> — the condition is decided in " ++
            "the browser, on each view: name one, dynamic-if=\"signedIn\", registered with " ++
            "Publr.islands.condition",
    },
    .{
        .sources = &.{
            source("components/fresh.dynamic.publr", fenced(posts_query, "<b>{posts.length}</b>")),
            source("content/uses.publr", fenced(
                "import Fresh from '../components/fresh.dynamic.publr';",
                "<Fresh dynamic-if=\"signed-in\" />",
            )),
        },
        .message = "content/uses.publr: <Fresh dynamic-if=\"signed-in\"> — a condition's name " ++
            "is a letter, then letters, digits or _",
    },
    .{
        .sources = &.{
            source("content/index.publr", fenced("const posts = Publr.build.getCollection();", "")),
        },
        .message = "content/index.publr: getCollection() reads the type its place in " ++
            "content/ names (content/posts/ reads post), and this template has none: " ++
            "name the type, getCollection({ type: 'post' })",
    },
    .{
        .sources = &.{
            source("content/index.publr", fenced("const posts = Publr.getCollection();", "")),
        },
        .message = "content/index.publr: Publr.* is namespaced by when the answer is known: " ++
            "Publr.build.* or Publr.request.*, not Publr.getCollection",
    },
    .{
        .sources = &.{
            source("content/visit.publr", fenced("const who = Publr.request.session;", "")),
        },
        .message = "content/visit.publr reads the dynamic API (Publr.request), so it is dynamic " ++
            "and its name has to say so. Rename it to visit.dynamic.publr",
    },
    .{
        .sources = &.{
            source("content/posts/[slug].publr", fenced("const who = Publr.request.session;", "")),
        },
        .message = "content/posts/[slug].publr reads the dynamic API (Publr.request), so it is " ++
            "dynamic and its name has to say so. Rename it to [slug].dynamic.publr",
    },
    .{
        .sources = &.{
            index_page,
            source("layouts/base.publr", fenced("const who = Publr.build.session;", "")),
        },
        .message = "layouts/base.publr: Publr.build.session — who is signed in is only known " ++
            "per request: Publr.request.session",
    },
    .{
        .sources = &.{ index_page, source(
            "components/mixed.dynamic.publr",
            fenced("const who = Publr.request.session;\n" ++ posts_query, ""),
        ) },
        .message = "Template components/mixed.dynamic.publr is using the dynamic API " ++
            "(Publr.request), so it renders per request. Read everything through the " ++
            "dynamic API: Publr.request.*, not Publr.build.*",
    },
    .{
        .sources = &.{ index_page, source(
            "components/x.publr",
            fenced("const posts = Publr.build.getCollection({ limit: 3 });", ""),
        ) },
        .message = "components/x.publr: getCollection() reads the type its place in " ++
            "content/ names (content/posts/ reads post), and this template has none: " ++
            "name the type, getCollection({ type: 'post' })",
    },
    .{
        .sources = &.{
            source("content/[slug].publr", fenced("const slug = Astro.params.slug;", "")),
        },
        .message = "content/[slug].publr: the Publr format has no Astro vocabulary: a page " ++
            "reads through Publr.build and Publr.request, and a component its props",
    },
    .{
        .sources = &.{source("content/index.publr", "<p><slot /></p>")},
        .message = "content/index.publr: <slot /> belongs in a layout or component, not a page",
    },
    .{
        .sources = &.{source("content/index.publr", "<Base></Base>")},
        .message = "content/index.publr: <Base> is not imported",
    },
    .{
        .sources = &.{source("content/index.publr", "<div><span></div>")},
        .message = "content/index.publr: </div> closes an open <span>",
    },
    .{
        .sources = &.{source("content/index.publr", fenced(
            "const base = '/shop';",
            "<p>Hi</p>\n<script src={`${base}/app.js`} defer></script>",
        ))},
        .message = "content/index.publr: line 5: <script> is written out as it is, so " ++
            "`src={...}` would reach the page as text. Give a literal address: " ++
            "`src=\"/app.js\"` is put under the site's base path by itself",
    },
    .{
        .sources = &.{source("content/index.publr", "<p>Hi</p>\n<style media = {wide}></style>")},
        .message = "content/index.publr: line 2: <style> is written out as it is, so " ++
            "`media={...}` would reach the page as text. Give a literal value",
    },
    .{
        .sources = &.{
            source("content/index.publr", fenced("import Base from '../layouts/nope.publr';", "")),
        },
        .message = "content/index.publr: import of ../layouts/nope.publr — no such template " ++
            "(layouts/nope.publr)",
    },
    // Islands.
    .{
        .sources = &.{
            greeting_component,
            source("content/oops.publr", fenced(greeting_import, "<Greeting />")),
        },
        .message = dynamic_placement,
    },
    .{
        .sources = &.{
            greeting_component,
            source("content/oops.publr", fenced(greeting_import, "<Greeting island />")),
        },
        .message = dynamic_placement,
    },
    .{
        .sources = &.{
            latest_component,
            source("content/oops.publr", fenced(latest_import, "<Latest dynamic />")),
        },
        .message = "content/oops.publr: <Latest dynamic> — components/latest.publr is static, " ++
            "so it is a choice: <Latest /> renders it into this page, <Latest island /> " ++
            "makes it a fragment of its own",
    },
    .{
        .sources = &.{
            source("components/latest.publr", fenced(
                posts_query,
                "{props.heading ?? \"\"}{posts.length}",
            )),
            source("content/oops.publr", fenced(
                latest_import ++ "\n" ++ posts_query,
                "{posts.map((p) => (<Latest heading={p.title} island />))}",
            )),
        },
        .message = "content/oops.publr: place island directives outside computed JSX",
    },
    .{
        .sources = &.{
            latest_component,
            source("content/oops.publr", fenced(latest_import, "<Latest prerender={false} />")),
        },
        .message = "content/oops.publr: <Latest prerender={false}> only means something on an " ++
            "island: an embedded component is part of the page",
    },
    .{
        .sources = &.{
            latest_component,
            source("content/oops.publr", fenced(latest_import, "<Latest island prerender />")),
        },
        .message = "content/oops.publr: <Latest prerender>: an island's placeholder is its " ++
            "prerender already; delete `prerender`. Children give it a placeholder of your " ++
            "own, prerender={false} none",
    },
    .{
        .sources = &.{
            source("components/welcome.dynamic.publr", fenced(
                "const who = Publr.request.session;",
                "{who?.email ?? \"\"}",
            )),
            source("content/oops.publr", fenced(
                "import Welcome from '../components/welcome.dynamic.publr';",
                "<Welcome dynamic prerender={false}>a fallback</Welcome>",
            )),
        },
        .message = "content/oops.publr: <Welcome prerender={false}>: its children already " ++
            "take the prerender's place; delete prerender={false}",
    },
    .{
        .sources = &.{
            source("components/kidded.dynamic.publr", fenced(
                "const session = Publr.request.session;",
                "<b>{session?.email ?? \"\"}</b><slot />",
            )),
            index_page,
        },
        .message = "components/kidded.dynamic.publr: <slot /> — a dynamic island has no " ++
            "children, only a fallback it replaces; what a call site must supply is a prop",
    },
    .{
        .sources = &.{
            latest_component,
            source("content/oops.publr", fenced(latest_import, "<Latest cache=\"60\" />")),
        },
        .message = "content/oops.publr: <Latest cache> only means something on an island: an " ++
            "embedded component is part of the page",
    },
    .{
        .sources = &.{ latest_component, source(
            "content/oops.publr",
            fenced(latest_import, "<head></head><Latest island cache=\"soon\" />"),
        ) },
        .message = "content/oops.publr: <Latest cache=\"soon\"> — cache takes a number of seconds",
    },
    .{
        .sources = &.{
            latest_component,
            source("content/a.publr", fenced(
                latest_import,
                "<head></head><Latest island cache=\"0\" />",
            )),
            source("content/b.publr", fenced(
                latest_import,
                "<head></head><Latest island cache=\"5\" />",
            )),
        },
        .message = "content/b.publr: <Latest cache=\"5\"> — another call site names the same " ++
            "island with cache=\"0\"; one fragment, one policy",
    },
    .{
        .sources = &.{
            latest_component,
            source("content/headless.publr", fenced(latest_import, "<Latest island />")),
        },
        .message = "Page content/headless.publr has islands but writes no <head> to carry the " ++
            "island loader",
    },
    // `.dynamic` on something that reads nothing is refused, component or page.
    .{
        .sources = &.{
            source("components/pure.dynamic.publr", "---\n---\n<b>{props.who ?? \"?\"}</b>"),
            index_page,
        },
        .message = "components/pure.dynamic.publr reads nothing, so every render is the same " ++
            "bytes — `.dynamic` would make it uncacheable for no gain. Rename it to pure.publr",
    },
    .{
        .sources = &.{
            source("content/still.dynamic.publr", "---\n---\n<head></head><p>constant</p>"),
        },
        .message = "content/still.dynamic.publr reads nothing, so every render is the same " ++
            "bytes — `.dynamic` would make it uncacheable for no gain. Rename it to still.publr",
    },
    // A component that reads only the store may be `.dynamic`, and the call site has
    // to agree.
    .{
        .sources = &.{
            source("components/fresh.dynamic.publr", fenced(posts_query, "<b>{posts.length}</b>")),
            source("content/wrong.publr", fenced(
                "import Fresh from '../components/fresh.dynamic.publr';",
                "<head></head><Fresh island />",
            )),
        },
        .message = "content/wrong.publr: components/fresh.dynamic.publr is dynamic, so it " ++
            "renders per request wherever it is placed. Say so here: <Fresh dynamic />",
    },
    .{
        .sources = &.{source("content/index.publr", fenced(
            "const go = Publr.build.redirect('/elsewhere');",
            "",
        ))},
        .message = "content/index.publr: Publr.build.redirect() — a build writes files " ++
            "and cannot redirect: Publr.request.redirect()",
    },
    .{
        .sources = &.{
            index_page,
            source("components/go.dynamic.publr", fenced(
                "const go = Publr.request.redirect('/elsewhere');",
                "",
            )),
        },
        .message = "components/go.dynamic.publr: only a page can redirect, " ++
            "not a layout or a component",
    },
    .{
        .sources = &.{source("content/index.publr", fenced(
            "const flag = Publr.build.userField('cloud.welcomed');",
            "",
        ))},
        .message = "content/index.publr: Publr.build.userField() — who is signed in is only " ++
            "known per request: Publr.request.userField()",
    },
    .{
        .sources = &.{source("content/index.publr", fenced(
            "const labels = { held: 'Held' }; const shown = Publr.t(labels.held);",
            "",
        ))},
        .message = "content/index.publr: Publr.t takes its texts as literal strings, so " ++
            "translators are given them: write each text in the call (Publr.t('Held'), one " ++
            "call per text where a value chooses between them); values go in { name: value } " ++
            "as placeholders (Publr.t('On {version}', { version }))",
    },
    .{
        .sources = &.{source("content/index.publr", fenced(
            "const one = '{count} item'; " ++
                "const shown = Publr.tn(one, '{count} items', 2, { count: '2' });",
            "",
        ))},
        .message = "content/index.publr: Publr.tn takes its texts as literal strings, so " ++
            "translators are given them: write each text in the call (Publr.t('Held'), one " ++
            "call per text where a value chooses between them); values go in { name: value } " ++
            "as placeholders (Publr.t('On {version}', { version }))",
    },
    .{
        .sources = &.{source("content/me.dynamic.publr", fenced(
            "const flag = Publr.request.userField('welcomed');",
            "",
        ))},
        .message = "content/me.dynamic.publr: userField() names `<group>.<field>`: welcomed",
    },
    .{
        .sources = &.{source("content/index.publr", fenced(
            "const seen = Publr.build.call('cloud.welcome');",
            "",
        ))},
        .message = "content/index.publr: Publr.build.call() — a build writes files and runs " ++
            "no operation: Publr.request.call()",
    },
    .{
        .sources = &.{source("content/go.dynamic.publr", fenced(
            "const seen = Publr.request.call('welcome');",
            "",
        ))},
        .message = "content/go.dynamic.publr: call() names an operation, " ++
            "`<namespace>.<verb>` or `app.<feature>.<verb>`: welcome",
    },
    .{
        .sources = &.{source("content/go.dynamic.publr", fenced(
            "const seen = Publr.request.call('app.welcome');",
            "",
        ))},
        .message = "content/go.dynamic.publr: call() names an operation, " ++
            "`<namespace>.<verb>` or `app.<feature>.<verb>`: app.welcome",
    },
    .{
        .sources = &.{source("content/index.publr", fenced(
            "Publr.build.redirect('/elsewhere');",
            "",
        ))},
        .message = "content/index.publr: Publr.build.redirect() — a build writes files " ++
            "and cannot redirect: Publr.request.redirect()",
    },
    .{
        .sources = &.{source("content/go.dynamic.publr", fenced(
            "Publr.go.redirect('/elsewhere');",
            "",
        ))},
        .message = "content/go.dynamic.publr: Publr.* is namespaced by when the answer is " ++
            "known: Publr.build.* or Publr.request.*, not Publr.go",
    },
};

test "redirect: a page answers with the path its expression gives, or renders" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{source("content/login.dynamic.publr",
        \\---
        \\const session = Publr.request.session;
        \\if (session) {
        \\  Publr.request.redirect('/spaces/mine');
        \\}
        \\---
        \\<head></head><p>sign in</p><p>{!session ? "visitor" : "member"}</p>
    )}, .{});
    defer destroy(program);

    const index = program.find("content/login.dynamic.publr").?;
    var target: ?[]const u8 = null;
    const signed_in: TestContext = .{
        .arena = arena,
        .live = true,
        .email = "ada@example.com",
        .redirected = &target,
    };
    const visitor: TestContext = .{
        .arena = arena,
        .live = true,
        .redirected = &target,
    };

    try testing.expect(program.templates[index].dynamic);
    try testing.expectError(error.Redirect, render_test(arena, program, index, &signed_in));
    try testing.expectEqualStrings("/spaces/mine", target.?);
    const page = try render_test(arena, program, index, &visitor);
    try testing.expect(contains(page, "sign in"));
    try testing.expect(contains(page, "<p>visitor</p>"));
}

test "call: a page runs an operation when it renders, after its redirects" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{source("content/welcome.dynamic.publr",
        \\---
        \\const session = Publr.request.session;
        \\if (!session) {
        \\  Publr.request.redirect('/login');
        \\} else {
        \\  Publr.request.call('app.cloud.welcome');
        \\}
        \\Publr.request.call('stats.view');
        \\---
        \\<p>welcome</p>
    )}, .{});
    defer destroy(program);

    const index = program.find("content/welcome.dynamic.publr").?;
    var calls: std.ArrayList([]const u8) = .empty;
    var target: ?[]const u8 = null;
    const member: TestContext = .{
        .arena = arena,
        .live = true,
        .email = "ada@example.com",
        .calls = &calls,
        .redirected = &target,
    };
    const visitor: TestContext = .{
        .arena = arena,
        .live = true,
        .calls = &calls,
        .redirected = &target,
    };

    try testing.expect(contains(try render_test(arena, program, index, &member), "welcome"));
    try testing.expectEqual(@as(usize, 2), calls.items.len);
    try testing.expectEqualStrings("app.cloud.welcome", calls.items[0]);
    try testing.expectEqualStrings("stats.view", calls.items[1]);

    // Redirected before the calls: nothing runs for a visitor sent elsewhere.
    try testing.expectError(error.Redirect, render_test(arena, program, index, &visitor));
    try testing.expectEqual(@as(usize, 2), calls.items.len);
}

test "conditions: `!`, `&&` and `||` mean what they mean in JavaScript, operands included" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{source("content/who.dynamic.publr",
        \\---
        \\const session = Publr.request.session;
        \\const agent = Publr.request.header('user-agent');
        \\---
        \\<p>[{session && agent ? "both" : "not both"}|{!session || !agent ? "gap" : "none"}]</p>
        \\<i>{agent && agent.length}|{"agent " + (agent || "nobody")}|{false}|{0}</i>
    )}, .{});
    defer destroy(program);

    const index = program.find("content/who.dynamic.publr").?;
    const full: TestContext = .{
        .arena = arena,
        .live = true,
        .email = "a@b.c",
        .user_agent = "x",
    };
    const half: TestContext = .{
        .arena = arena,
        .live = true,
        .user_agent = "x",
    };

    try testing.expect(contains(try render_test(arena, program, index, &full), "[both|none]"));
    try testing.expect(contains(try render_test(arena, program, index, &half), "[not both|gap]"));
    const operands = try render_test(arena, program, index, &half);
    try testing.expect(contains(operands, "<i>1|agent x||0</i>"));
}

test "userField: the signed-in user's custom field as text, null when not there" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{source("content/me.dynamic.publr",
        \\---
        \\const welcomed = Publr.request.userField('cloud.welcomed');
        \\const home = Publr.request.userField('cloud.default_space');
        \\---
        \\<p>[{welcomed ?? "never"}|{home ?? "none"}]</p>
    )}, .{});
    defer destroy(program);

    const index = program.find("content/me.dynamic.publr").?;
    const member: TestContext = .{
        .arena = arena,
        .live = true,
        .user_fields = &.{.{ "cloud.welcomed", "true" }},
    };
    const nobody: TestContext = .{
        .arena = arena,
        .live = true,
    };

    try testing.expect(program.templates[index].dynamic);
    try testing.expect(contains(try render_test(arena, program, index, &member), "[true|none]"));
    try testing.expect(contains(try render_test(arena, program, index, &nobody), "[never|none]"));
}

const card_component = source("components/card.publr", fenced(
    "const item = props.item;",
    "<li>{item.title}{props.note ?? \"\"}</li>",
));

test "unsupported constructs fail naming them" {
    for (refusals) |case| {
        const message = try refuse(case.sources, .{});
        defer testing.allocator.free(message);

        try testing.expectEqualStrings(case.message, message);
    }
}

test "the limits refuse an app that is too big, naming what" {
    var diagnostic: Diagnostic = .{
        .arena = testing.allocator,
    };
    const long = try testing.allocator.alloc(u8, source_bytes_max + 1);
    defer testing.allocator.free(long);
    @memset(long, 'x');

    const long_sources = [_]Source{source("content/index.publr", long)};
    const too_long = load(testing.allocator, &long_sources, &diagnostic, .{});
    try testing.expectError(error.SourceTooLong, too_long);
    const named = "content/index.publr is longer than a template may be";
    try testing.expectEqualStrings(named, diagnostic.message);
    testing.allocator.free(diagnostic.message);

    const many: [templates_max + 1]Source = @splat(index_page);
    const too_many = load(testing.allocator, &many, &diagnostic, .{});
    try testing.expectError(error.TooManyTemplates, too_many);

    const layout_only = [_]Source{source("layouts/base.publr", "")};
    const none = load(testing.allocator, &layout_only, &diagnostic, .{});
    try testing.expectError(error.NoPages, none);

    // One element more than the limit allows.
    const deep = repeated(nesting_max + 1, "<div>") ++ repeated(nesting_max + 1, "</div>");
    const message = try refuse(&.{source("content/index.publr", deep)}, .{});
    defer testing.allocator.free(message);
    const nested = "content/index.publr: markup nests deeper than 64 levels";
    try testing.expectEqualStrings(nested, message);
}

test "`.dynamic` on a component reading only the store: a credentialed island, never kept" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("components/fresh.dynamic.publr", fenced(posts_query, "<b>{posts.length}</b>")),
        source("content/uses.publr", fenced(
            "import Fresh from '../components/fresh.dynamic.publr';",
            "<head></head><Fresh dynamic prerender={false} eager />",
        )),
    }, .{});
    defer destroy(program);

    const fresh = program.templates[program.find("components/fresh.dynamic.publr").?];
    try testing.expect(fresh.dynamic);
    try testing.expect(!fresh.reads_request);
    try testing.expect(program.islands[0].dynamic);
    try testing.expectEqual(@as(u32, 0), program.islands[0].max_age);
    const page = try render_test(arena, program, program.routes[0].template, &.{
        .arena = arena,
    });
    const placeholder = "<publr-island src=\"/_islands/fresh\" credentials></publr-island>";
    try testing.expect(contains(page, placeholder));
}

test "dynamic-if: a dynamic island the browser fetches only when its condition holds" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("components/fresh.dynamic.publr", fenced(posts_query, "<b>{posts.length}</b>")),
        source("content/uses.publr", fenced(
            "import Fresh from '../components/fresh.dynamic.publr';",
            "<head></head><Fresh dynamic-if=\"signedIn\" prerender={false} eager />",
        )),
    }, .{});
    defer destroy(program);

    try testing.expect(program.islands[0].dynamic);

    const page = try render_test(arena, program, program.routes[0].template, &.{
        .arena = arena,
    });
    const placeholder = "<publr-island src=\"/_islands/fresh\" credentials if=\"signedIn\">" ++
        "</publr-island>";
    try testing.expect(contains(page, placeholder));
    // Eager or not, never preloaded: a preload would fetch it whatever the condition says.
    try testing.expect(!contains(page, "rel=\"preload\""));
}

test "minify: markup collapses, whitespace that is content does not" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("content/index.publr",
            \\<html>
            \\  <body>
            \\    <p class="lead">
            \\      Some words
            \\    </p>
            \\    <a href="/one">one</a> <a href="/two">two</a>
            \\    <pre>  keep
            \\  this  </pre>
            \\  </body>
            \\</html>
        ),
    }, .{
        .minify = true,
    });
    defer destroy(program);

    const page = try render_test(arena, program, 0, &.{
        .arena = arena,
    });
    const expected = "<html> <body> <p class=\"lead\"> Some words </p> <a href=\"/one\">one</a> " ++
        "<a href=\"/two\">two</a> <pre>  keep\n  this  </pre> </body> </html>";
    try testing.expectEqualStrings(expected, page);
}

test "minify: a script in a component's children keeps its lines" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("layouts/base.publr",
            \\<main>
            \\  <slot />
            \\</main>
        ),
        source("content/plain.publr",
            \\---
            \\import Base from '../layouts/base.publr';
            \\---
            \\<Base>
            \\  <script>
            \\    // a note
            \\    const answer = 1;
            \\  </script>
            \\</Base>
        ),
        source("content/scripted.publr",
            \\---
            \\import Base from '../layouts/base.publr';
            \\const steps = [1, 2].map((step) => step * 2);
            \\---
            \\<Base>
            \\  <p>{steps.length}</p>
            \\  <script>
            \\    // a note
            \\    const answer = 1;
            \\  </script>
            \\</Base>
        ),
    }, .{
        .minify = true,
    });
    defer destroy(program);

    for (program.routes) |route| {
        const page = try render_test(arena, program, route.template, &.{
            .arena = arena,
        });

        if (std.mem.indexOf(u8, page, "// a note\n    const answer = 1;") == null) {
            std.debug.print("{s}: {s}\n", .{ program.templates[route.template].rel, page });
            return error.TestUnexpectedResult;
        }
    }
}

test "dynamic site: every template is live and `island` embeds, plain server rendering" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("components/greeting.dynamic.publr", fenced(
            "const session = Publr.request.session;",
            "{session?.email ?? \"nobody\"}",
        )),
        source("components/latest.publr", fenced(posts_query, "<b>{posts.length}</b><slot />")),
        source("content/index.publr",
            \\---
            \\import Greeting from '../components/greeting.dynamic.publr';
            \\import Latest from '../components/latest.publr';
            \\---
            \\<Greeting dynamic>…</Greeting><Latest island>more</Latest>
        ),
    }, .{
        .dynamic = true,
    });
    defer destroy(program);

    try testing.expect(program.routes[0].live);
    try testing.expectEqual(@as(usize, 0), program.islands.len);
    const live_ctx: TestContext = .{
        .arena = arena,
        .live = true,
    };
    const page = try render_test(arena, program, program.routes[0].template, &live_ctx);
    try testing.expectEqualStrings("nobody<b>2</b>more", page);
}

test "overrides: an added page becomes a route, an added component an importable name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("content/index.publr", fenced(
            "import Note from '../components/note.publr';",
            "<Note who=\"you\" />",
        )),
        .{
            .rel = "content/about.publr",
            .source = "<p>added</p>",
            .origin = .added,
        },
        .{
            .rel = "components/note.publr",
            .source = "<i>hi {props.who ?? \"there\"}</i>",
            .origin = .override,
        },
    }, .{});
    defer destroy(program);

    try testing.expectEqual(@as(usize, 2), program.routes.len);
    try testing.expectEqualStrings("/about", program.routes[1].pattern);
    const added = program.templates[program.routes[1].template].origin;
    try testing.expectEqual(Template.Origin.added, added);
    const home = try render_test(arena, program, program.routes[0].template, &.{
        .arena = arena,
    });
    try testing.expectEqualStrings("<i>hi you</i>", home);
}

test "invalid app paths and error-only apps fail loading gracefully" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var diagnostic: Diagnostic = .{
        .arena = arena_state.allocator(),
    };

    for ([_][]const u8{
        "",
        "content/.publr",
        "content/../index.publr",
        "content//index.publr",
        "content/index",
        "content/" ++ &@as([1024]u8, @splat('x')) ++ ".publr",
    }) |rel| {
        const sources = [_]Source{.{
            .rel = rel,
            .source = "<p>Hi</p>",
        }};
        try testing.expectError(
            error.Unsupported,
            load(
                testing.allocator,
                &sources,
                &diagnostic,
                .{},
            ),
        );
    }

    const only_error = [_]Source{.{
        .rel = "content/404.publr",
        .source = "<p>Missing</p>",
    }};
    try testing.expectError(error.NoPages, load(testing.allocator, &only_error, &diagnostic, .{}));
}

test "deep expressions and empty request names fail at app compilation" {
    for ([_][]const u8{
        "<p>{" ++ &@as([100]u8, @splat('[')) ++ "'text'" ++ &@as([100]u8, @splat(']')) ++ "}</p>",
        "---\nconst header_value = Publr.request.header('');\n---\n<p>Hi</p>",
        "---\nconst cookie_value = Publr.request.cookie('');\n---\n<p>Hi</p>",
    }) |template_text| {
        const message = try refuse(
            &.{
                .{
                    .rel = "content/index.dynamic.publr",
                    .source = template_text,
                },
            },
            .{},
        );
        defer testing.allocator.free(message);
        try testing.expect(message.len > 0);
    }
}

fn check_load_allocation_failure(gpa: std.mem.Allocator) !void {
    std.debug.assert(templates_max > 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diagnostic: Diagnostic = .{
        .arena = arena_state.allocator(),
    };
    const loaded = try load(
        gpa,
        &.{.{
            .rel = "content/index.publr",
            .source = "<p>Hi</p>",
        }},
        &diagnostic,
        .{},
    );
    defer gpa.destroy(loaded);
    defer loaded.deinit();
    try testing.expectEqual(@as(usize, 1), loaded.routes.len);
}

test "app loading releases allocations on every allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, check_load_allocation_failure, .{});
}

test "Publr.build.managed() picks what a page shows where it runs, and keeps it static" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("content/index.publr",
            \\---
            \\const managed = Publr.build.managed();
            \\---
            \\<p>{managed ? (<a href="/admin">Dashboard</a>) : (<a href="/new">Deploy now</a>)}</p>
        ),
    }, .{});
    defer destroy(program);

    const page = program.routes[0].template;

    try testing.expect(!program.routes[0].live);
    try testing.expect(!program.templates[page].dynamic);

    const own: TestContext = .{
        .arena = arena,
    };
    const cloud: TestContext = .{
        .arena = arena,
        .is_managed = true,
    };
    const on_own = try render_test(arena, program, page, &own);
    const on_cloud = try render_test(arena, program, page, &cloud);

    try testing.expect(std.mem.indexOf(u8, on_own, "Deploy now") != null);
    try testing.expect(std.mem.indexOf(u8, on_own, "Dashboard") == null);
    try testing.expect(std.mem.indexOf(u8, on_cloud, "Dashboard") != null);
    try testing.expect(std.mem.indexOf(u8, on_cloud, "Deploy now") == null);
}

test "Publr.build.base() starts an app's own links from its mount, whatever it is" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program = try load_test(&.{
        source("content/index.publr",
            \\---
            \\const base = Publr.build.base();
            \\const address = Publr.build.baseUrl();
            \\---
            \\<a href={`${base}/menu`}>Menu</a>
            \\<link rel="canonical" href={`${address}/menu`} />
        ),
    }, .{});
    defer destroy(program);

    const page = program.routes[0].template;

    try testing.expect(!program.templates[page].dynamic);

    const under: TestContext = .{
        .arena = arena,
        .mount_base = "/pos",
        .address = "https://mysite.com/pos",
    };
    const root: TestContext = .{
        .arena = arena,
    };

    const at_pos = try render_test(arena, program, page, &under);
    const at_root = try render_test(arena, program, page, &root);

    try testing.expect(std.mem.indexOf(u8, at_pos, "\"/pos/menu\"") != null);
    try testing.expect(std.mem.indexOf(u8, at_pos, "https://mysite.com/pos/menu") != null);
    try testing.expect(std.mem.indexOf(u8, at_root, "\"/menu\"") != null);
}

test "a link to /style.css is refused: public/style.css is in the page's stylesheet" {
    const message = try refuse(&.{source("content/index.publr",
        \\<html><head><link rel="stylesheet" href="/style.css?v=2" /></head></html>
    )}, .{});
    defer testing.allocator.free(message);
    try testing.expect(contains(message, "public/style.css is not a file of its own"));

    const program = try load_test(&.{source("content/index.publr",
        \\<html><head><link rel="stylesheet" href="/boutique.css" /></head></html>
    )}, .{});
    defer destroy(program);
}

/// `text` written `count` times over.
inline fn repeated(comptime count: u32, comptime text: []const u8) *const [count * text.len]u8 {
    const copies: [count][text.len]u8 = @splat(text[0..text.len].*);
    return @ptrCast(&copies);
}

test "a page named .isr is routed as its stem, built on its first visit" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const program = try load_test(&.{
        source("content/blog/[slug].isr.publr",
            \\---
            \\const post = Publr.build.getEntry();
            \\---
            \\<h1>{post.title}</h1>
        ),
        source("content/index.publr", "<p>Home</p>"),
    }, .{});
    defer destroy(program);

    var isr_routes: u32 = 0;

    for (program.routes) |route| {
        if (std.mem.eql(u8, route.pattern, "/blog/:slug")) {
            try testing.expect(route.isr);
            try testing.expect(!route.live);
            isr_routes += 1;
        } else {
            try testing.expect(!route.isr);
        }
    }

    try testing.expectEqual(@as(u32, 1), isr_routes);
}

test "reads: the record a [slug] page reads and the types its reads name, from its source" {
    const program = try load_test(&.{
        source("content/products/[slug].publr",
            \\---
            \\const item = Publr.build.getEntry({ type: 'post' });
            \\const posts = Publr.build.getCollection({ type: 'post', limit: 3 });
            \\---
            \\<p>{item.title}{posts.length}</p>
        ),
        source("content/index.publr",
            \\---
            \\const home = Publr.build.getEntry({ type: 'post', slug: 'first' });
            \\const found = Publr.build.query('*[_type == "post"]');
            \\---
            \\<p>{home.title}{found.length}</p>
        ),
    }, .{});
    defer destroy(program);

    const single = program.templates[program.find("content/products/[slug].publr").?];
    try testing.expectEqualStrings("post", single.entry.?.type_id);
    try testing.expect(!single.entry.?.first);
    try testing.expect(!single.reads.any);
    try testing.expectEqualStrings("post", single.reads.lists[0]);

    const index = program.templates[program.find("content/index.publr").?];
    try testing.expectEqualStrings("first", index.entry.?.slug.?);
    try testing.expect(index.reads.any);
    try testing.expect(index.features.len >= 2);
}

test "an error names the template's own line, in the frontmatter and in the body" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const program = try load_test(&.{
        source("content/front.publr",
            \\---
            \\import Base from '../layouts/plain.publr';
            \\const fine = 1;
            \\const broken = null;
            \\const name = broken.title;
            \\---
            \\<p>{fine}</p>
        ),
        source("content/body.publr",
            \\---
            \\const broken = null;
            \\---
            \\<ul>
            \\  <li>{'first'}</li>
            \\  {[1, 2].map((number) => (
            \\    <li>{number}</li>
            \\  ))}
            \\  <li>{broken.title}</li>
            \\</ul>
        ),
        source("layouts/plain.publr", "<slot />"),
    }, .{});
    defer destroy(program);

    for ([_][2][]const u8{
        .{ "content/front.publr", "content/front.publr:5" },
        .{ "content/body.publr", "content/body.publr:9" },
    }) |case| {
        var thrown: []const u8 = "";
        const ctx: TestContext = .{
            .arena = arena,
            .thrown = &thrown,
        };
        const rendered = render_test(arena, program, program.find(case[0]).?, &ctx);

        try testing.expectError(error.JavaScript, rendered);
        try testing.expect(contains(thrown, case[1]));
    }
}

test "Date: the build's time in a page built ahead, the request's in a dynamic one" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const program = try load_test(&.{
        source("content/built.publr", "<p>{Date.now()}|{new Date().getTime()}</p>"),
        source("content/drawn.dynamic.publr", "<p>{Date.now()}|{new Date(5000).getTime()}</p>"),
    }, .{});
    defer destroy(program);

    const ctx: TestContext = .{
        .arena = arena,
        .live = true,
    };
    const built = try render_test(arena, program, program.find("content/built.publr").?, &ctx);
    const drawn_index = program.find("content/drawn.dynamic.publr").?;
    const drawn = try render_test(arena, program, drawn_index, &ctx);

    try testing.expectEqualStrings("<p>1000|1000</p>", built);
    try testing.expectEqualStrings("<p>2000|5000</p>", drawn);
}

test "Math.random: flagged in a page built ahead unless said to be meant; free when dynamic" {
    // What it refuses or fails is said on the log, as expected here.
    std.testing.log_level = .err;

    const program = try load_test(&.{
        source("content/unmeant.publr", "<p>{Math.random() < 2 ? 'yes' : 'no'}</p>"),
        source("content/meant.publr",
            \\---
            \\// publr: random on purpose
            \\const pick = Math.random();
            \\---
            \\<p>{pick < 2 ? 'yes' : 'no'}</p>
        ),
        source("content/drawn.dynamic.publr", "<p>{Math.random() < 2 ? 'yes' : 'no'}</p>"),
    }, .{});
    defer destroy(program);

    const unmeant = program.templates[program.find("content/unmeant.publr").?];
    try testing.expectEqual(@as(usize, 1), unmeant.warnings.len);
    try testing.expect(contains(unmeant.warnings[0], "// publr: random on purpose"));

    const meant = program.templates[program.find("content/meant.publr").?];
    try testing.expectEqual(@as(usize, 0), meant.warnings.len);

    const drawn = program.templates[program.find("content/drawn.dynamic.publr").?];
    try testing.expectEqual(@as(usize, 0), drawn.warnings.len);
}
