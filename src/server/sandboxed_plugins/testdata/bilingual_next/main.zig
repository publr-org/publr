//! `bilingual`'s next version: its list turns the visitor's language choice off, so nobody is
//! sent to their browser's language and no cookie keeps the one they read.
const std = @import("std");
const publr = @import("publr");

const manifest: publr.Manifest = .{
    .name = "bilingual",
    .version = "0.2.0",
};

pub const In = struct {};

pub const Out = struct {
    /// Both languages, the main one first
    values: []const publr.dimension.Value,
    /// Whether visitors are sent to the language their browser asks for
    detect_language: bool,
};

const spoken = [_]publr.dimension.Value{
    .{
        .code = "en",
        .label = "English",
        .main = true,
    },
    .{
        .code = "pl",
        .label = "Polski",
        .address = "/pl",
    },
};

fn list(ctx: *publr.Ctx, _: In) publr.Error!Out {
    std.debug.assert(ctx.now().ms >= 0);
    std.debug.assert(spoken[0].main);

    return .{
        .values = &spoken,
        .detect_language = false,
    };
}

/// Lists the site's languages
///
/// Both languages, the main one first.
///
/// Example:
///   in: {}
///   out: { "values": [{ "code": "en", "label": "English", "address": "", "main": true },
///     { "code": "pl", "label": "Polski", "address": "/pl", "main": false }],
///     "detect_language": false }
pub const List = publr.operation.define(In, Out, .{
    .name = "spoken",
    .kind = .read,
    .run = list,
});

/// Pages in each language, under its own address.
const language = publr.dimension.define(.{
    .name = "bilingual",
    .addresses = true,
    .api = @import("api.zig"),
    .list = List,
});

pub const plugin = publr.plugin.define(manifest, .{
    .operations = [_]type{List},
    .dimensions = &.{language},
});
