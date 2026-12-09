//! How core writes the `site.output` pieces into a page: meta and links escaped and checked,
//! JSON-LD written from its value, markup through the sanitizer, approved scripts as declared.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const site_output = @import("../site_output.zig");
const free_json = @import("../free_json.zig");
const sanitize = @import("../../lib/sanitize.zig");
const Value = @import("../../publr/free_value.zig").Value;

const Pieces = site_output.Pieces;
const Meta = site_output.Meta;
const Link = site_output.Link;
const Output = site_output.Output;
const Placed = site_output.Placed;
const meta_max = site_output.meta_max;
const links_max = site_output.links_max;
const json_ld_max = site_output.json_ld_max;
const end_bytes_max = site_output.end_bytes_max;
const scripts_max = site_output.scripts_max;
const data_max = site_output.data_max;
const providers_max = @import("../contract.zig").providers_max;
const attribute_bytes_max: u32 = 4 << 10;

/// The kinds of link a provider may put on a page: none loads or runs anything.
const rels = [_][]const u8{
    "canonical",  "alternate",    "icon",      "apple-touch-icon", "manifest",
    "preconnect", "dns-prefetch", "author",    "license",          "me",
    "prev",       "next",         "shortlink",
};

/// What goes before `</head>`: the meta tags, the links, the JSON-LD. A piece that breaks a
/// rule (a link to `javascript:`, a stylesheet, a meta with no name) is refused, and so is
/// the page: `error.Invalid`.
pub fn write_head(writer: *std.Io.Writer, pieces: Pieces) (sdk.Error || error{WriteFailed})!void {
    std.debug.assert(pieces.meta.len <= meta_max * providers_max);

    if (pieces.meta.len > meta_max or pieces.links.len > links_max) {
        return error.Invalid;
    }

    if (pieces.json_ld.len > json_ld_max) {
        return error.Invalid;
    }

    for (pieces.meta) |meta| {
        try write_meta(writer, meta);
    }

    for (pieces.links) |link| {
        try write_link(writer, link);
    }

    for (pieces.json_ld) |value| {
        try writer.writeAll("<script type=\"application/ld+json\">");
        try write_json_ld(writer, value);
        try writer.writeAll("</script>");
    }
}

/// What goes before `</body>`: the markup, through the sanitizer, then the approved scripts.
pub fn write_end(
    arena: std.mem.Allocator,
    writer: *std.Io.Writer,
    output: Output,
) (sdk.Error || error{WriteFailed})!void {
    std.debug.assert(sanitize.input_bytes_max >= end_bytes_max);
    std.debug.assert(output.scripts.len <= scripts_max);

    const end = output.pieces.end;

    if (end.len > end_bytes_max) {
        return error.Invalid;
    }

    if (end.len > 0) {
        const cleaned = sanitize.sanitize(arena, end, .content) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
        };

        try writer.writeAll(cleaned);
    }

    for (output.scripts) |placed| {
        try write_script(arena, writer, placed);
    }
}

/// `<script src defer data-*></script>`, or the file's text inside the tag.
/// A placed script's tag: its address with the owner's settings filled in, each setting as
/// `data-<name>` too, then the provider's own `data-*` (one a setting already names is left
/// out), then its file's text.
fn write_script(
    arena: std.mem.Allocator,
    writer: *std.Io.Writer,
    placed: Placed,
) (sdk.Error || error{WriteFailed})!void {
    const script = placed.script;
    const model = @import("../../model/site_script.zig");

    std.debug.assert(placed.data.len <= data_max);

    if (model.problem(script) != null or !model.ready(script, placed.values)) {
        return error.Invalid;
    }

    try writer.writeAll("<script");

    if (script.src.len > 0) {
        try writer.writeAll(" src=\"");
        try write_attribute(writer, try model.filled_src(arena, script, placed.values));
        try writer.writeAll("\" defer");
    }

    for (placed.values) |one| {
        try writer.print(" data-{s}=\"", .{one.name});
        try write_attribute(writer, one.value);
        try writer.writeAll("\"");
    }

    for (placed.data) |one| {
        if (model.setting_of(script, one.name) != null) {
            continue;
        }

        try writer.print(" data-{s}=\"", .{one.name});
        try write_attribute(writer, one.value);
        try writer.writeAll("\"");
    }

    try writer.writeAll(">");
    try writer.writeAll(script.body);
    try writer.writeAll("</script>");
}

fn write_meta(writer: *std.Io.Writer, meta: Meta) (sdk.Error || error{WriteFailed})!void {
    const by_name = meta.name.len > 0;

    if (by_name == (meta.property.len > 0)) {
        return error.Invalid;
    }

    std.debug.assert(by_name or meta.property.len > 0);

    try writer.writeAll(if (by_name) "<meta name=\"" else "<meta property=\"");
    try write_attribute(writer, if (by_name) meta.name else meta.property);
    try writer.writeAll("\" content=\"");
    try write_attribute(writer, meta.content);
    try writer.writeAll("\">");
}

fn write_link(writer: *std.Io.Writer, link: Link) (sdk.Error || error{WriteFailed})!void {
    if (!allowed_rel(link.rel) or !allowed_href(link.href)) {
        return error.Invalid;
    }

    std.debug.assert(link.href.len > 0);

    try writer.writeAll("<link rel=\"");
    try write_attribute(writer, link.rel);
    try writer.writeAll("\" href=\"");
    try write_attribute(writer, link.href);
    try writer.writeAll("\"");

    const names = [_][]const u8{ "hreflang", "type", "sizes" };
    const values = [_][]const u8{ link.hreflang, link.type, link.sizes };

    for (names, values) |name, value| {
        if (value.len > 0) {
            try writer.print(" {s}=\"", .{name});
            try write_attribute(writer, value);
            try writer.writeAll("\"");
        }
    }

    try writer.writeAll(">");
}

fn allowed_rel(rel: []const u8) bool {
    std.debug.assert(rels.len > 0);

    for (rels) |one| {
        if (std.ascii.eqlIgnoreCase(one, rel)) {
            return true;
        }
    }

    return false;
}

/// An http(s) address or a path on the site; never `//host`, which leaves it.
pub fn allowed_href(href: []const u8) bool {
    if (href.len == 0 or href.len > attribute_bytes_max) {
        return false;
    }

    std.debug.assert(href.len > 0);

    const lower_http = std.ascii.startsWithIgnoreCase(href, "http://") or
        std.ascii.startsWithIgnoreCase(href, "https://");
    const on_site = href[0] == '/' and !(href.len > 1 and (href[1] == '/' or href[1] == '\\'));

    return lower_http or on_site;
}

fn write_attribute(
    writer: *std.Io.Writer,
    text: []const u8,
) (sdk.Error || error{WriteFailed})!void {
    std.debug.assert(attribute_bytes_max > 0);

    if (text.len > attribute_bytes_max) {
        return error.Invalid;
    }

    for (text) |char| {
        switch (char) {
            '<' => try writer.writeAll("&lt;"),
            '>' => try writer.writeAll("&gt;"),
            '&' => try writer.writeAll("&amp;"),
            '"' => try writer.writeAll("&quot;"),
            else => try writer.writeByte(char),
        }
    }
}

/// The value as JSON, every `<`, `>` and `&` as an escape, so nothing in it ends the script.
fn write_json_ld(writer: *std.Io.Writer, value: Value) (sdk.Error || error{WriteFailed})!void {
    var buffer: [16 << 10]u8 = undefined;
    var fixed: std.Io.Writer = .fixed(&buffer);

    free_json.write(&fixed, value) catch |err| switch (err) {
        error.WriteFailed => return error.Invalid,
        else => |other| return other,
    };

    const json = fixed.buffered();

    std.debug.assert(json.len <= buffer.len);

    for (json) |char| {
        switch (char) {
            '<' => try writer.writeAll("\\u003c"),
            '>' => try writer.writeAll("\\u003e"),
            '&' => try writer.writeAll("\\u0026"),
            else => try writer.writeByte(char),
        }
    }
}

test "a link leaves only for http(s) or a path on the site, and never loads a stylesheet" {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);

    try std.testing.expect(allowed_href("/posts"));
    try std.testing.expect(allowed_href("https://example.com/a"));
    try std.testing.expect(!allowed_href("//evil.test/x"));
    try std.testing.expect(!allowed_href("/\\evil.test"));
    try std.testing.expect(!allowed_href("javascript:alert(1)"));
    try std.testing.expect(!allowed_href(""));
    try std.testing.expectError(error.Invalid, write_head(&writer, .{
        .links = &.{.{
            .rel = "stylesheet",
            .href = "/x.css",
        }},
    }));
    try std.testing.expectError(error.Invalid, write_head(&writer, .{
        .meta = &.{.{
            .name = "a",
            .property = "b",
            .content = "both",
        }},
    }));
    try std.testing.expectError(error.Invalid, write_head(&writer, .{
        .meta = &.{.{
            .content = "neither",
        }},
    }));
}
