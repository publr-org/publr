//! Where a template's imports lead. Inside the app a template is named by its path from
//! the app's folder, `layouts/base.publr`; an import may also leave the app by `../` into
//! the project's apps folder, to another app's templates or a folder of shared ones (a
//! folder with no `app.zon`), and such a template is named from the apps folder,
//! `../shared/navbar.publr`. Nothing leaves the apps folder.
const std = @import("std");
const markdown_page = @import("markdown_page.zig");

/// How a template from outside the app is named: `../<folder>/<path>`.
pub const outside_prefix = "../";
/// How a plugin's component is named: `plugin:<name>/<Component>.publr`, imported as
/// `plugin:<name>/<Component>`.
pub const plugin_prefix = "plugin:";

/// `plugin:<name>/<Component>` (or with `.publr`) as the template it names, or null when
/// `spec` names no plugin's component: a plugin's name, then a capitalized component name.
pub fn plugin_component(arena: std.mem.Allocator, spec: []const u8) Error!?[]const u8 {
    std.debug.assert(spec.len > 0);

    if (!std.mem.startsWith(u8, spec, plugin_prefix)) {
        return null;
    }

    const rest = spec[plugin_prefix.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return error.Unsupported;
    const plugin = rest[0..slash];
    const file = rest[slash + 1 ..];
    const name = if (std.mem.endsWith(u8, file, ".publr")) file[0 .. file.len - 6] else file;
    // A component drawn for each visitor (`Account.dynamic`), as an app's own.
    const dynamic = std.mem.endsWith(u8, name, ".dynamic");
    const stem = if (dynamic) name[0 .. name.len - ".dynamic".len] else name;

    if (plugin.len == 0 or stem.len == 0 or !std.ascii.isUpper(stem[0])) {
        return error.Unsupported;
    }

    for (plugin) |char| {
        if (!std.ascii.isLower(char) and !std.ascii.isDigit(char) and char != '_') {
            return error.Unsupported;
        }
    }

    for (stem) |char| {
        if (!std.ascii.isAlphanumeric(char)) {
            return error.Unsupported;
        }
    }

    return try std.fmt.allocPrint(arena, "{s}{s}/{s}.publr", .{ plugin_prefix, plugin, name });
}

/// The plugin a component's template name (`plugin:cart/MiniCart.publr`) is from.
pub fn plugin_of(name: []const u8) []const u8 {
    std.debug.assert(std.mem.startsWith(u8, name, plugin_prefix));

    const rest = name[plugin_prefix.len..];

    return rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len];
}

/// Whose words a template's messages are: a plugin's component's, its plugin's; empty for
/// the app's own (the page's translator says the app's).
pub fn domain_of(rel: []const u8) []const u8 {
    std.debug.assert(rel.len > 0);

    if (!std.mem.startsWith(u8, rel, plugin_prefix)) {
        return "";
    }

    return plugin_of(rel);
}

pub const segments_max: u32 = 64;
pub const imports_max: u32 = 256;

pub const Error = error{ Unsupported, OutOfMemory };

/// What `spec`, imported by the template named `from`, names: a path inside the app, or
/// `../<folder>/<path>` outside it. `folder` is the app's own folder, so a path that leads
/// back into the app is the app's own name for it.
pub fn resolve(
    arena: std.mem.Allocator,
    from: []const u8,
    spec: []const u8,
    folder: []const u8,
) Error![]const u8 {
    std.debug.assert(from.len > 0);
    std.debug.assert(spec.len > 0);

    if (try plugin_component(arena, spec)) |named| {
        return named;
    }

    // Inside a plugin's component, `./Other.publr` is another of the plugin's.
    if (std.mem.startsWith(u8, from, plugin_prefix)) {
        const base = std.fs.path.basename(spec);
        const plugin = plugin_of(from);
        const spec_in = try std.fmt.allocPrint(arena, "{s}{s}/{s}", .{
            plugin_prefix,
            plugin,
            base,
        });

        return try plugin_component(arena, spec_in) orelse error.Unsupported;
    }

    var segments: std.ArrayList([]const u8) = .empty;
    const dir = from[0 .. std.mem.lastIndexOfScalar(u8, from, '/') orelse 0];

    try walk(arena, &segments, dir);
    try walk(arena, &segments, spec);

    const items = segments.items;

    if (items.len == 0 or std.mem.eql(u8, items[items.len - 1], "..")) {
        return error.Unsupported;
    }

    const outside = std.mem.eql(u8, items[0], "..");

    if (outside and items.len < 3) {
        return error.Unsupported;
    }

    const own = outside and folder.len > 0 and std.mem.eql(u8, items[1], folder);
    const kept = if (own) items[2..] else items;

    std.debug.assert(kept.len > 0);

    return std.mem.join(arena, "/", kept);
}

/// Adds `path`'s segments to `segments`: `.` stays, `..` climbs, once past the app's own
/// folder into the apps folder and never past that.
fn walk(
    arena: std.mem.Allocator,
    segments: *std.ArrayList([]const u8),
    path: []const u8,
) Error!void {
    std.debug.assert(segments.items.len <= segments_max);
    std.debug.assert(path.len <= 1 << 16);

    var parts = std.mem.splitScalar(u8, path, '/');

    while (parts.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".")) {
            continue;
        }

        if (std.mem.eql(u8, segment, "..")) {
            try climb(arena, segments);
            continue;
        }

        if (segments.items.len == segments_max) {
            return error.Unsupported;
        }

        try segments.append(arena, segment);
    }
}

fn climb(arena: std.mem.Allocator, segments: *std.ArrayList([]const u8)) Error!void {
    std.debug.assert(segments.items.len <= segments_max);

    const items = segments.items;

    if (items.len == 0) {
        return segments.append(arena, "..");
    }

    if (std.mem.eql(u8, items[0], "..") and items.len == 1) {
        return error.Unsupported;
    }

    _ = segments.pop();

    std.debug.assert(segments.items.len < items.len or items.len == 0);
}

/// Static module paths, parsed with the same TSX grammar at build time and reload.
pub fn specs(
    comptime syntax: type,
    arena: std.mem.Allocator,
    source: []const u8,
    filename: []const u8,
) Error![]const []const u8 {
    return module_specs(syntax, arena, source, filename, .templates);
}

/// The PJSX components a template imports: `plugin:<plugin>/<Component>.ptsx`, or
/// `../interactive/<Component>.ptsx` in a plugin's own component.
pub fn component_specs(
    comptime syntax: type,
    arena: std.mem.Allocator,
    source: []const u8,
    filename: []const u8,
) Error![]const []const u8 {
    return module_specs(syntax, arena, source, filename, .components);
}

const SpecKind = enum { templates, components };

/// The module read for its imports alone: with HTML's `<br>` in its JSX, or with XML's
/// `<link>…</link>`, whichever it is written in. Compiling the template holds it to its own.
fn module_tree(
    comptime syntax: type,
    arena: std.mem.Allocator,
    body: []const u8,
    filename: []const u8,
) Error!*syntax.ast.Node {
    std.debug.assert(filename.len > 0);

    for ([_]bool{ true, false }) |void_elements| {
        return syntax.syntax.parse(arena, body, filename, .{
            .void_elements = void_elements,
        }) catch |err| {
            if (err == error.OutOfMemory) {
                return error.OutOfMemory;
            }

            continue;
        };
    }

    return error.Unsupported;
}

fn module_specs(
    comptime syntax: type,
    arena: std.mem.Allocator,
    source: []const u8,
    filename: []const u8,
    kind: SpecKind,
) Error![]const []const u8 {
    std.debug.assert(source.len <= 1 << 24);
    std.debug.assert(filename.len > 0);

    if (std.mem.endsWith(u8, filename, ".md")) {
        if (kind == .components) {
            return &.{};
        }

        const layout = try markdown_page.layout_of(arena, source) orelse return &.{};
        return try arena.dupe([]const u8, &.{layout});
    }

    var found: std.ArrayList([]const u8) = .empty;
    const helper = std.mem.endsWith(u8, filename, ".js") or std.mem.endsWith(u8, filename, ".ts");
    const body = frontmatter(source) orelse if (helper) source else return &.{};
    const tree = try module_tree(syntax, arena, body, filename);

    for (tree.statements) |statement| {
        switch (statement.type) {
            .ImportDeclaration, .ExportNamedDeclaration, .ExportAllDeclaration => {},
            else => continue,
        }

        const literal = statement.source orelse continue;
        const spec = literal.value.string;

        if (!wanted(spec, kind)) continue;

        if (found.items.len == imports_max) {
            return error.Unsupported;
        }

        try found.append(arena, spec);
    }

    return found.items;
}

fn wanted(spec: []const u8, kind: SpecKind) bool {
    std.debug.assert(spec.len > 0);

    const component = std.mem.endsWith(u8, spec, ".ptsx");

    if (kind == .components) {
        return component;
    }

    const template = std.mem.endsWith(u8, spec, ".publr") or
        std.mem.startsWith(u8, spec, plugin_prefix);

    return template or std.mem.endsWith(u8, spec, ".js") or std.mem.endsWith(u8, spec, ".ts");
}

fn frontmatter(source: []const u8) ?[]const u8 {
    std.debug.assert(source.len <= 1 << 24);

    const start = std.mem.trimStart(u8, source, " \t\r\n");

    if (!std.mem.startsWith(u8, start, "---")) {
        return null;
    }

    const after = start[3..];
    const end = std.mem.indexOf(u8, after, "\n---") orelse return null;

    std.debug.assert(end <= after.len);

    return after[0..end];
}

const Case = struct {
    wanted: []const u8,
    from: []const u8,
    spec: []const u8,
};

test "an import resolves inside the app, out to the apps folder, and back into the app" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]Case{
        .{
            .wanted = "layouts/b.publr",
            .from = "content/a.publr",
            .spec = "../layouts/b.publr",
        },
        .{
            .wanted = "content/x.publr",
            .from = "content/a.publr",
            .spec = "./x.publr",
        },
        .{
            .wanted = "../shared/a.publr",
            .from = "layouts/b.publr",
            .spec = "../../shared/a.publr",
        },
        .{
            .wanted = "../shared/mark.publr",
            .from = "../shared/nav.publr",
            .spec = "mark.publr",
        },
        .{
            .wanted = "layouts/b.publr",
            .from = "../shared/a.publr",
            .spec = "../www/layouts/b.publr",
        },
    };

    for (cases) |case| {
        const resolved = try resolve(arena, case.from, case.spec, "www");

        try std.testing.expectEqualStrings(case.wanted, resolved);
    }

    const other = try resolve(arena, "layouts/a.publr", "../../www/base.publr", "waitlist");

    try std.testing.expectEqualStrings("../www/base.publr", other);
}

test "an import may not leave the apps folder, nor name the apps folder itself" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const refused = [_][2][]const u8{
        .{ "layouts/a.publr", "../../../x.publr" },
        .{ "layouts/a.publr", "../../x.publr" },
        .{ "../shared/a.publr", "../../x.publr" },
    };

    for (refused) |pair| {
        try std.testing.expectError(error.Unsupported, resolve(arena, pair[0], pair[1], "www"));
    }
}

test "the frontmatter's .publr imports are listed, nothing else" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        \\---
        \\// a comment
        \\import Base from '../layouts/base.publr';
        \\import Nav from "../../shared/nav.publr"
        \\import Disclosure from '../interactive/Disclosure.ptsx';
        \\const post = Publr.build.getEntry();
        \\---
        \\<p>import Not from 'a.publr'</p>
    ;
    const found = try specs(@import("pjsx_syntax").template_syntax, arena, source, "index.publr");

    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expectEqualStrings("../layouts/base.publr", found[0]);
    try std.testing.expectEqualStrings("../../shared/nav.publr", found[1]);

    const components = try component_specs(
        @import("pjsx_syntax").template_syntax,
        arena,
        source,
        "index.publr",
    );

    try std.testing.expectEqual(@as(usize, 1), components.len);
    try std.testing.expectEqualStrings("../interactive/Disclosure.ptsx", components[0]);
    try std.testing.expectEqual(
        @as(usize, 0),
        (try specs(
            @import("pjsx_syntax").template_syntax,
            arena,
            "<p>no frontmatter</p>",
            "index.publr",
        )).len,
    );
}

test "JSX in the frontmatter, HTML's or XML's, never hides the imports" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const syntax = @import("pjsx_syntax").template_syntax;
    const sources = [_][]const u8{
        "---\nimport Base from './base.publr';\nconst icon = <link rel=\"icon\">;\n---\n",
        "---\nimport Base from './base.publr';\nconst item = <link>{url}</link>;\n---\n",
    };

    for (sources) |source| {
        const found = try specs(syntax, arena, source, "content/index.publr");

        try std.testing.expectEqual(@as(usize, 1), found.len);
        try std.testing.expectEqualStrings("./base.publr", found[0]);
    }
}

test "a Markdown page's one import is its layout" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const syntax = @import("pjsx_syntax").template_syntax;

    const found = try specs(syntax, arena, "---\nlayout: ../layouts/base.publr\n---\n# x", "a.md");
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("../layouts/base.publr", found[0]);
    try std.testing.expectEqual(@as(usize, 0), (try specs(syntax, arena, "# x", "b.md")).len);
}

test "multiline helper imports and reexports use module grammar" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const found = try specs(@import("pjsx_syntax").template_syntax, arena_state.allocator(),
        \\import {
        \\  seed,
        \\} from './seed.ts'; // trailing comment
        \\export { seed as generate } from './seed.ts'; import './setup.js';
        \\const text = "import fake from './fake.js'";
    , "lib/helpers.js");
    try std.testing.expectEqual(@as(usize, 3), found.len);
    try std.testing.expectEqualStrings("./setup.js", found[2]);
}

test "a plugin's component is named by its plugin and its capitalized name" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const named = (try plugin_component(arena, "plugin:cart/MiniCart")).?;

    try std.testing.expectEqualStrings("plugin:cart/MiniCart.publr", named);
    try std.testing.expectEqualStrings("cart", plugin_of(named));
    try std.testing.expectEqualStrings(named, (try plugin_component(arena, named)).?);
    try std.testing.expect(try plugin_component(arena, "../shared/nav.publr") == null);
    try std.testing.expectError(error.Unsupported, plugin_component(arena, "plugin:cart/mini"));
    try std.testing.expectError(error.Unsupported, plugin_component(arena, "plugin:Cart/Mini"));
    try std.testing.expectError(error.Unsupported, plugin_component(arena, "plugin:cart/../X"));
    try std.testing.expectEqualStrings(
        "plugin:cart/Basket.dynamic.publr",
        (try plugin_component(arena, "plugin:cart/Basket.dynamic")).?,
    );
    try std.testing.expectError(error.Unsupported, plugin_component(arena, "plugin:cart/.dynamic"));
    try std.testing.expectEqualStrings(
        "plugin:cart/Line.publr",
        try resolve(arena, named, "./Line.publr", "shop"),
    );
}
