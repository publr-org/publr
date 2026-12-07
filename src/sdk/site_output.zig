//! Core's half of the `site.output` contract (`publr/site.zig`): every enabled provider's
//! pieces for a page, in the administrator's order, through the mod `site.pieces`, then
//! written by core itself: meta and links escaped and checked, JSON-LD written from its
//! value, markup through the sanitizer.
const std = @import("std");
const sdk = @import("../sdk.zig");
const public = @import("../publr/site.zig");
const contract_module = @import("contract.zig");
const free_json = @import("free_json.zig");
const sanitize = @import("../lib/sanitize.zig");
const registry = @import("../server/registry.zig");
const Value = @import("../publr/free_value.zig").Value;

pub const Page = public.Page;
pub const Pieces = public.Pieces;
pub const Meta = public.Meta;
pub const Link = public.Link;
pub const contract = public.output;
/// What a built page carrying the pieces depends on for the providers' choice
/// (`contract.choice_dependency_key`).
pub const choice_key = "providers:" ++ public.output.contract_name;

pub const meta_max: u32 = 64;
pub const links_max: u32 = 32;
pub const json_ld_max: u32 = 16;
pub const end_bytes_max: u32 = 64 << 10;
const attribute_bytes_max: u32 = 4 << 10;

/// The kinds of link a provider may put on a page: none loads or runs anything.
const rels = [_][]const u8{
    "canonical",  "alternate",    "icon",      "apple-touch-icon", "manifest",
    "preconnect", "dns-prefetch", "author",    "license",          "me",
    "prev",       "next",         "shortlink",
};

/// Every enabled provider's pieces for `page`, as the mod `site.pieces` leaves them. A
/// provider that fails fails the page: a page never goes out quietly missing its pieces.
pub fn collect(page_ctx: *sdk.Ctx, page: Page) sdk.Error!Pieces {
    std.debug.assert(page.app.len > 0);
    std.debug.assert(page.path.len > 0);

    // Core asks, not the visitor: the pieces are the same for everyone who reads the page,
    // and what the providers read is still recorded as the page's reads.
    var asking = page_ctx.*;

    asking.caller = .system;

    const ctx = &asking;
    const found = try contract_module.providers(ctx, contract, .{});
    var all: Pieces = .{};

    for (found) |provider| {
        const given = try provider.call(ctx, .pieces, page);

        all = try joined(ctx.arena, all, given);
    }

    if (!registry.SDK.modified(ctx, public.mod_name)) {
        return all;
    }

    const changed = try registry.SDK.modify_all(ctx, public.mod_name, public.Applied, &.{.{
        .page = page,
        .pieces = all,
    }});

    std.debug.assert(changed.len == 1);

    return changed[0].pieces;
}

/// `first` and then `next`; a meta tag `first` already names is left out.
fn joined(arena: std.mem.Allocator, first: Pieces, next: Pieces) error{OutOfMemory}!Pieces {
    std.debug.assert(first.meta.len <= meta_max * contract_module.providers_max);

    var meta: std.ArrayList(Meta) = .empty;

    try meta.appendSlice(arena, first.meta);

    for (next.meta) |one| {
        if (!named(meta.items, one)) {
            try meta.append(arena, one);
        }
    }

    const end = if (first.end.len == 0)
        next.end
    else if (next.end.len == 0)
        first.end
    else
        try std.mem.concat(arena, u8, &.{ first.end, next.end });

    return .{
        .meta = meta.items,
        .links = try std.mem.concat(arena, Link, &.{ first.links, next.links }),
        .json_ld = try std.mem.concat(arena, Value, &.{ first.json_ld, next.json_ld }),
        .end = end,
    };
}

fn named(list: []const Meta, meta: Meta) bool {
    std.debug.assert(list.len <= meta_max * contract_module.providers_max);

    for (list) |one| {
        const same_name = meta.name.len > 0 and std.mem.eql(u8, one.name, meta.name);
        const same_property = meta.property.len > 0 and
            std.mem.eql(u8, one.property, meta.property);

        if (same_name or same_property) {
            return true;
        }
    }

    return false;
}

/// What goes before `</head>`: the meta tags, the links, the JSON-LD. A piece that breaks a
/// rule (a link to `javascript:`, a stylesheet, a meta with no name) is refused, and so is
/// the page: `error.Invalid`.
pub fn write_head(writer: *std.Io.Writer, pieces: Pieces) (sdk.Error || error{WriteFailed})!void {
    std.debug.assert(pieces.meta.len <= meta_max * contract_module.providers_max);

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

/// What goes before `</body>`: the markup, through the sanitizer.
pub fn write_end(
    arena: std.mem.Allocator,
    writer: *std.Io.Writer,
    pieces: Pieces,
) (sdk.Error || error{WriteFailed})!void {
    std.debug.assert(sanitize.input_bytes_max >= end_bytes_max);

    if (pieces.end.len == 0) {
        return;
    }

    if (pieces.end.len > end_bytes_max) {
        return error.Invalid;
    }

    const cleaned = sanitize.sanitize(arena, pieces.end, .content) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
    };

    try writer.writeAll(cleaned);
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

test "the first provider's meta tag stands; links, data and markup add up in order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first: Pieces = .{
        .meta = &.{.{
            .property = "og:title",
            .content = "First",
        }},
        .end = "<p>one</p>",
    };
    const next: Pieces = .{
        .meta = &.{
            .{
                .property = "og:title",
                .content = "Second",
            },
            .{
                .name = "description",
                .content = "Kept",
            },
        },
        .links = &.{.{
            .rel = "icon",
            .href = "/icon.png",
        }},
        .end = "<p>two</p>",
    };
    const both = try joined(arena, first, next);

    try std.testing.expectEqual(2, both.meta.len);
    try std.testing.expectEqualStrings("First", both.meta[0].content);
    try std.testing.expectEqualStrings("Kept", both.meta[1].content);
    try std.testing.expectEqual(1, both.links.len);
    try std.testing.expectEqualStrings("<p>one</p><p>two</p>", both.end);
}
