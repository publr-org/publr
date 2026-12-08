//! Two variations of the site's pages, one per visitor.
//!
//! The plugin installed request hooks are tested with: each page is read in variation `b`
//! for a visitor who brings `?splitter=b` or a `splitter=b` cookie, kept in that cookie.
//! `?splitter_fail=1` makes the hook fail after choosing; `?splitter_reach=1` makes it choose
//! another plugin's dimension; a hook that sees a cookie not its own says so in a cookie.
const std = @import("std");
const publr = @import("publr");

const manifest: publr.Manifest = .{
    .name = "splitter",
    .version = "0.1.0",
};

pub const In = struct {};

pub const Out = struct {
    /// Every variation, the main one first
    values: []const publr.dimension.Value,
};

const variations = [_]publr.dimension.Value{
    .{
        .code = "a",
        .label = "A",
        .main = true,
    },
    .{
        .code = "b",
        .label = "B",
    },
};

fn list(ctx: *publr.Ctx, _: In) publr.Error!Out {
    std.debug.assert(ctx.now().ms >= 0);
    std.debug.assert(variations[0].main);

    return .{
        .values = &variations,
    };
}

/// Lists the splitter's variations
///
/// Every variation, the main one first.
///
/// Example:
///   in: {}
///   out: { "values": [{ "code": "a", "label": "A", "address": "", "main": true },
///     { "code": "b", "label": "B", "address": "", "main": false }] }
pub const List = publr.operation.define(In, Out, .{
    .name = "variations",
    .kind = .read,
    .run = list,
});

/// A page read per variation.
const variation = publr.dimension.define(.{
    .name = "splitter",
    .api = @import("api.zig"),
    .list = List,
});

/// Reads each page in the visitor's variation
fn split(ctx: *publr.Ctx, request: *publr.PageRequest) publr.Error!void {
    std.debug.assert(ctx.now().ms >= 0);
    std.debug.assert(request.path().len > 0);

    const asked = request.query("splitter") orelse request.cookie("splitter") orelse return;

    if (request.cookie("publr_session") != null or request.header("authorization") != null) {
        try request.set_cookie("splitter_saw", "foreign", 60);
    }

    request.choose("splitter", asked);
    try request.set_cookie("splitter", asked, 60);

    if (request.query("splitter_reach") != null) {
        request.choose("sampler_edition", "print");
    }

    if (request.query("splitter_fail") != null) {
        return error.Invalid;
    }
}

pub const plugin = publr.plugin.define(manifest, .{
    .operations = [_]type{List},
    .dimensions = &.{variation},
    .permissions = &.{
        .{
            .key = "request.dimension",
            .reason = "Reads each page in the visitor's variation, kept in a cookie",
        },
    },
    .hooks = &.{
        publr.hook.request(split),
    },
});
