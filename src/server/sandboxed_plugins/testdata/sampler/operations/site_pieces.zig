//! What the sampler adds to every page
//!
//! Its title as Open Graph's, structured data naming the page, a line at the end of the
//! body (with a script, which never reaches the page), its two scripts once approved, and
//! `noindex` on the not-found page.
//!
//! Example:
//!   in: { "app": "www", "path": "/" }
//!   out: { "meta": [{ "property": "og:title", "content": "Sampled" }] }
const publr = @import("publr");
const std = @import("std");

const Page = publr.site.Page;
const Pieces = publr.site.Pieces;

const Data = struct {
    @"@context": []const u8 = "https://schema.org",
    @"@type": []const u8 = "WebPage",
    name: []const u8,
    url: []const u8,
};

fn run(ctx: *publr.Ctx, page: Page) publr.Error!Pieces {
    std.debug.assert(page.app.len > 0);
    std.debug.assert(page.path.len > 0);

    const title = if (page.title.len > 0) page.title else "Sampled";

    if (page.not_found) {
        return .{
            .meta = try dupe(publr.site.Meta, ctx, &.{.{
                .name = "robots",
                .content = "noindex",
            }}),
        };
    }

    return .{
        .meta = try dupe(publr.site.Meta, ctx, &.{.{
            .property = "og:title",
            .content = title,
        }}),
        .links = try dupe(publr.site.Link, ctx, &.{.{
            .rel = "canonical",
            .href = page.path,
        }}),
        .json_ld = try dupe(publr.Value, ctx, &.{try publr.value.of(ctx.arena(), Data{
            .name = title,
            .url = page.path,
        })}),
        .end = "<p class=\"sampled\">Sampled <b>here</b></p><script>alert(1)</script>",
        .scripts = try dupe(publr.site.ScriptUse, ctx, &.{
            .{
                .name = "hello",
                .data = try dupe(publr.site.Data, ctx, &.{.{
                    .name = "page",
                    .value = page.path,
                }}),
            },
            .{
                .name = "pixel",
            },
        }),
    };
}

pub const operation = publr.operation.define(Page, Pieces, .{
    .name = "site_pieces",
    .kind = .read,
    .run = run,
});

fn dupe(comptime Item: type, ctx: *publr.Ctx, items: []const Item) publr.Error![]const Item {
    std.debug.assert(items.len > 0);

    return ctx.arena().dupe(Item, items) catch error.OutOfMemory;
}
