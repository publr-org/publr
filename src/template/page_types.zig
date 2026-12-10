//! The type a page is served as, named by the extension of its route's last segment:
//! `content/feed.xml.publr` is `/feed.xml`, served as XML. Everything else is HTML.

const std = @import("std");
const compile = @import("compile.zig");

pub const html = "text/html; charset=utf-8";

/// The text formats a template can write, by extension.
const known = [_][2][]const u8{
    .{ "html", html },
    .{ "htm", html },
    .{ "xml", "application/xml; charset=utf-8" },
    .{ "rss", "application/rss+xml; charset=utf-8" },
    .{ "atom", "application/atom+xml; charset=utf-8" },
    .{ "xsl", "application/xslt+xml; charset=utf-8" },
    .{ "json", "application/json; charset=utf-8" },
    .{ "jsonld", "application/ld+json; charset=utf-8" },
    .{ "webmanifest", "application/manifest+json; charset=utf-8" },
    .{ "txt", "text/plain; charset=utf-8" },
    .{ "md", "text/markdown; charset=utf-8" },
    .{ "csv", "text/csv; charset=utf-8" },
    .{ "ics", "text/calendar; charset=utf-8" },
    .{ "vcf", "text/vcard; charset=utf-8" },
    .{ "css", "text/css; charset=utf-8" },
    .{ "js", "text/javascript; charset=utf-8" },
    .{ "svg", "image/svg+xml; charset=utf-8" },
};

/// The type of a route's page: "/feed.xml" is XML; "/", "/posts/:slug" and "/docs/*" are
/// HTML.
pub fn of_pattern(pattern: []const u8) []const u8 {
    std.debug.assert(pattern.len > 0);
    std.debug.assert(pattern[0] == '/');

    const segment = pattern[std.mem.lastIndexOfScalar(u8, pattern, '/').? + 1 ..];

    if (segment.len == 0 or segment[0] == ':' or segment[0] == '*') {
        return html;
    }

    return of_name(segment);
}

/// The type of what a template writes: a page under `content/` by its name, anything
/// else (a layout, a component, an island) HTML.
pub fn of_template(rel: []const u8) []const u8 {
    std.debug.assert(rel.len > 0);
    std.debug.assert(rel[0] != '/');

    const page = std.mem.startsWith(u8, rel, "content/") and
        (std.mem.endsWith(u8, rel, ".publr") or compile.is_markdown_page(rel));

    if (!page) {
        return html;
    }

    const stem = compile.stem_of(rel);
    const name = stem[std.mem.lastIndexOfScalar(u8, stem, '/').? + 1 ..];

    return of_name(name);
}

pub fn is_html(media_type: []const u8) bool {
    std.debug.assert(media_type.len > 0);
    std.debug.assert(std.mem.indexOfScalar(u8, media_type, '/') != null);

    return std.mem.startsWith(u8, media_type, "text/html");
}

/// HTML or an XML format: text in it is escaped, and an element is markup.
pub fn is_markup(media_type: []const u8) bool {
    std.debug.assert(media_type.len > 0);
    std.debug.assert(std.mem.indexOfScalar(u8, media_type, '/') != null);

    return is_html(media_type) or std.mem.indexOf(u8, media_type, "xml") != null;
}

fn of_name(name: []const u8) []const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(std.mem.indexOfScalar(u8, name, '/') == null);

    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return html;

    if (dot == 0) {
        return html;
    }

    const extension = name[dot + 1 ..];

    for (known) |entry| {
        if (std.ascii.eqlIgnoreCase(extension, entry[0])) {
            return entry[1];
        }
    }

    return html;
}

test "a page is served as the type its route's extension names" {
    try std.testing.expectEqualStrings(html, of_pattern("/"));
    try std.testing.expectEqualStrings(html, of_pattern("/posts/:slug"));
    try std.testing.expectEqualStrings(html, of_pattern("/docs/*"));
    try std.testing.expectEqualStrings(html, of_pattern("/v1.2"));
    try std.testing.expectEqualStrings(html, of_pattern("/.well"));
    try std.testing.expectEqualStrings(html, of_pattern("/about.html"));
    try std.testing.expectEqualStrings("application/xml; charset=utf-8", of_pattern("/feed.xml"));
    try std.testing.expectEqualStrings("application/json; charset=utf-8", of_pattern("/a/b.JSON"));
    try std.testing.expectEqualStrings("text/plain; charset=utf-8", of_pattern("/robots.txt"));
}

test "a template writes its page's type; layouts and components write HTML" {
    const xml = "application/xml; charset=utf-8";

    try std.testing.expectEqualStrings(xml, of_template("content/feed.xml.publr"));
    try std.testing.expectEqualStrings(xml, of_template("content/blog/feed.xml.dynamic.publr"));
    try std.testing.expectEqualStrings(xml, of_template("content/feed.xml.isr.publr"));
    try std.testing.expectEqualStrings(html, of_template("content/index.publr"));
    try std.testing.expectEqualStrings(html, of_template("content/posts/[slug].publr"));
    try std.testing.expectEqualStrings(html, of_template("content/about.md"));
    try std.testing.expectEqualStrings(html, of_template("layouts/feed.xml.publr"));
    try std.testing.expect(!is_html(xml));
    try std.testing.expect(is_html(html));
    try std.testing.expect(is_markup(xml));
    try std.testing.expect(is_markup(of_pattern("/logo.svg")));
    try std.testing.expect(!is_markup(of_pattern("/now.json")));
}
