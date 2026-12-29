//! A file's title, alt text and caption on a site in two languages, on the test plugin
//! `bilingual`, whose name for its languages is its own.
const std = @import("std");
const registry = @import("../registry.zig");
const media = @import("../../operations/media.zig");
const files_module = @import("../../lib/files.zig");
const encode = @import("../../lib/image/encode.zig");
const Site = @import("scenarios_language_choice.zig").Site;

const Update = media.edit.Update;

test "a file's words are kept in each language, and one emptied reads the main one's again" {
    var site: Site = undefined;
    try site.init(@embedFile("sandboxed_plugin_bilingual"));
    defer site.deinit();

    const arena = site.harness.arena_state.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", arena);
    var disk = try files_module.Disk.open(std.testing.io, root);
    defer disk.close();

    var system = site.system();
    system.files = .{
        .disk = &disk,
    };
    try system.files.?.write(.incoming, "upload0001", try encode.sample_png(arena, 8, 4));

    const id = (try registry.SDK.dispatch(&system, media.Upload, .{
        .upload = "upload0001",
        .filename = "harbour.png",
    })).id;

    _ = try registry.SDK.dispatch(&system, Update, .{
        .id = id,
        .title = "Harbour",
        .alt = "Boats",
        .translations = &.{.{
            .code = "pl",
            .title = "Port",
            .alt = "",
            .caption = "",
        }},
    });
    try expect_polish(&site, id, "Port");

    // What is not given stays.
    _ = try registry.SDK.dispatch(&system, Update, .{
        .id = id,
        .credit = "Ann",
    });
    try expect_polish(&site, id, "Port");

    // The admin's form sends every language, empty ones too.
    _ = try registry.SDK.dispatch(&system, Update, .{
        .id = id,
        .credit = "Eve",
        .translations = &.{.{
            .code = "pl",
            .title = "",
            .alt = "",
            .caption = "",
        }},
    });
    try expect_polish(&site, id, "");
}

fn expect_polish(site: *Site, id: []const u8, title: []const u8) !void {
    std.debug.assert(id.len > 0);

    var reading = site.system();
    const detail = try registry.SDK.dispatch(&reading, media.edit.Get, .{
        .id = id,
    });

    try std.testing.expectEqualStrings("Harbour", detail.media.title);
    try std.testing.expectEqualStrings("Boats", detail.alt);
    try std.testing.expectEqual(@as(usize, 1), detail.translations.len);
    try std.testing.expectEqualStrings("pl", detail.translations[0].code);
    try std.testing.expectEqualStrings(title, detail.translations[0].title);
    try std.testing.expectEqualStrings("", detail.translations[0].alt);
}
