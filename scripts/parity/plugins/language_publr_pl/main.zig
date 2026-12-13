//! Polski: Publr in Polish.
//!
//! A few of the words of Publr itself, for the examples that name a translated site.
const std = @import("std");
const publr = @import("publr");

const manifest: publr.Manifest = .{
    .name = "language_publr_pl",
    .version = "0.1.0",
    .translates = "publr",
    .locale = "pl",
};

const translations = [_]publr.plugin.Translation{.{
    .locale = "pl",
    .label = "Polski",
    .po = @embedFile("i18n/pl.po"),
}};

pub const plugin = publr.plugin.define(manifest, .{
    .translations = translations,
});

test {
    std.testing.refAllDecls(@This());
}
